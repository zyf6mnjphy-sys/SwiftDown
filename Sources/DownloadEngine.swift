import Foundation
import AppKit

final class DownloadEngine: NSObject, ObservableObject {
    @Published var tasks: [DownloadTaskItem] = []
    @Published var totalSpeedBytesPerSec: Double = 0
    @Published var bridgeReady: Bool = false
    @Published private(set) var hasUnreadCompletion = false

    @Published var downloadDirectory: String {
        didSet { UserDefaults.standard.set(downloadDirectory, forKey: "downloadDirectory") }
    }
    @Published var maxConcurrentDownloads: Int {
        didSet { UserDefaults.standard.set(maxConcurrentDownloads, forKey: "maxConcurrentDownloads") }
    }
    @Published var segmentsPerDownload: Int {
        didSet { UserDefaults.standard.set(segmentsPerDownload, forKey: "segmentsPerDownload") }
    }
    @Published var openWindowOnNewDownload: Bool {
        didSet { UserDefaults.standard.set(openWindowOnNewDownload, forKey: "openWindowOnNewDownload_v2") }
    }
    @Published private(set) var launchAtLogin: Bool

    var onNewDownloadAdded: ((DownloadTaskItem) -> Void)?
    var onDownloadCompleted: ((DownloadTaskItem) -> Void)?
    var onStatsChanged: (() -> Void)?
    var onTaskStateChanged: (() -> Void)?

    static let bundleId = "com.personal.swiftdown"
    static let bridgePort: UInt16 = 17823

    static var supportDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/SwiftDown", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private let tasksFileURL: URL
    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(bundleId).plist")
    }

    private var activeWorkers: [UUID: ActiveDownloadWorker] = [:]
    private let stateQueue = DispatchQueue(label: "com.personal.swiftdown.state")
    private var taskTimer: Timer?
    private var lastDownloadedSnapshot: [UUID: Int64] = [:]

    init(tasksFileURL: URL = DownloadEngine.supportDir.appendingPathComponent("tasks.json")) {
        self.tasksFileURL = tasksFileURL
        let ud = UserDefaults.standard
        let defaultDownloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
        self.downloadDirectory = ud.string(forKey: "downloadDirectory") ?? defaultDownloads
        self.maxConcurrentDownloads = ud.object(forKey: "maxConcurrentDownloads") as? Int ?? 3
        self.segmentsPerDownload = ud.object(forKey: "segmentsPerDownload") as? Int ?? 8
        self.openWindowOnNewDownload = ud.object(forKey: "openWindowOnNewDownload_v2") as? Bool ?? false
        self.launchAtLogin = FileManager.default.fileExists(atPath: Self.launchAgentURL.path)
        super.init()
        loadTasks()
        taskTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.updateTasks()
        }
    }

    var activeCount: Int {
        tasks.filter { $0.status == .downloading }.count
    }

    private func updateTasks() {
        let now = Date()
        var retryReady = false
        var totalSpeed: Double = 0
        var changed = false
        for i in tasks.indices {
            let id = tasks[i].id
            if let deadline = tasks[i].retryAt, deadline <= now {
                tasks[i].rateLimit?.retryAt = nil
                retryReady = true
            } else if tasks[i].status == .downloading {
                let current = tasks[i].downloadedBytes
                let prev = lastDownloadedSnapshot[id] ?? current
                let delta = max(0, current - prev)
                let instant = Double(delta) / 0.5
                let smoothed = tasks[i].speedBytesPerSec > 0
                    ? tasks[i].speedBytesPerSec * 0.55 + instant * 0.45
                    : instant
                tasks[i].speedBytesPerSec = smoothed
                lastDownloadedSnapshot[id] = current
                totalSpeed += smoothed
                changed = true
            } else if tasks[i].speedBytesPerSec != 0 {
                tasks[i].speedBytesPerSec = 0
                lastDownloadedSnapshot.removeValue(forKey: id)
                changed = true
            }
        }
        if retryReady {
            scheduleNext()
            onTaskStateChanged?()
        }
        if totalSpeedBytesPerSec != totalSpeed {
            totalSpeedBytesPerSec = totalSpeed
            changed = true
        }
        if changed {
            onStatsChanged?()
        }
    }

    // MARK: - Persistence

    private func loadTasks() {
        guard let data = try? Data(contentsOf: tasksFileURL),
              var decoded = try? JSONDecoder().decode([DownloadTaskItem].self, from: data) else {
            return
        }
        // Pause active transfers and pending retries on relaunch, preserving any server deadline.
        // Also migrate legacy temp files stored under Application Support into destinationDirectory/<filename>.swdownload.
        let fm = FileManager.default
        var migrated = false
        for i in decoded.indices {
            if decoded[i].status == .downloading || decoded[i].retryAt != nil {
                decoded[i].status = .paused
            }
            if decoded[i].status != .completed && !decoded[i].segments.isEmpty {
                let desiredTemp = URL(fileURLWithPath: decoded[i].destinationDirectory, isDirectory: true)
                    .appendingPathComponent("\(decoded[i].filename).swdownload").path
                if decoded[i].tempFilePath != desiredTemp && fm.fileExists(atPath: decoded[i].tempFilePath) {
                    try? fm.createDirectory(atPath: decoded[i].destinationDirectory, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: desiredTemp), (try? fm.moveItem(atPath: decoded[i].tempFilePath, toPath: desiredTemp)) != nil {
                        decoded[i].tempFilePath = desiredTemp
                        migrated = true
                    }
                }
            }
        }
        self.tasks = decoded
        if migrated { persistTasks() }
    }

    func persistTasks() {
        let snapshot = tasks
        stateQueue.async { [tasksFileURL] in
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: tasksFileURL, options: .atomic)
            }
        }
    }

    // MARK: - Enqueue & Lifecycle

    enum EnqueueResult {
        case enqueued(DownloadTaskItem)
        case skippedDuplicate(existing: DownloadTaskItem)
    }

    @MainActor @discardableResult
    func enqueue(_ req: DownloadRequestPayload) -> EnqueueResult {
        let dir = req.destinationDirectory.flatMap { $0.isEmpty ? nil : $0 } ?? downloadDirectory
        let url = req.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let suppliedName = req.filename.flatMap { name -> String? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : sanitizeFilename(trimmed)
        }
        if let existing = DownloadDeduplicator.findDuplicate(
            urls: [url], filename: suppliedName, destinationDirectory: dir, in: tasks
        ) {
            return .skippedDuplicate(existing: existing)
        }
        let id = UUID()
        let guessedName = suppliedName ?? sanitizeFilename(inferFilename(from: url))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tempPath = uniqueTempPath(directory: dir, filename: guessedName)

        let item = DownloadTaskItem(
            id: id,
            url: url,
            finalURL: nil,
            filename: guessedName,
            destinationDirectory: dir,
            tempFilePath: tempPath,
            finalFilePath: nil,
            referrer: req.referrer,
            cookies: req.cookies,
            userAgent: req.userAgent,
            totalBytes: req.totalBytes ?? -1,
            downloadedBytes: 0,
            supportsRanges: false,
            segmentCount: 1,
            segments: [],
            status: .queued,
            errorMessage: nil,
            createdAt: Date(),
            completedAt: nil
        )

        tasks.insert(item, at: 0)
        persistTasks()
        onNewDownloadAdded?(item)
        scheduleNext()
        onTaskStateChanged?()
        return .enqueued(item)
    }

    func pause(id: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }),
              tasks[idx].status == .downloading || tasks[idx].status == .queued else { return }
        pauseTask(at: idx)
        persistTasks()
        scheduleNext()
        onTaskStateChanged?()
    }

    private func pauseTask(at index: Int) {
        let id = tasks[index].id
        activeWorkers.removeValue(forKey: id)?.cancel()
        lastDownloadedSnapshot.removeValue(forKey: id)
        tasks[index].status = .paused
        tasks[index].speedBytesPerSec = 0
    }

    func resume(id: UUID) {
        if let idx = tasks.firstIndex(where: { $0.id == id }) {
            guard tasks[idx].status == .paused || tasks[idx].status == .failed else { return }
            let item = tasks[idx]
            if item.status == .failed, duplicate(of: item) != nil { return }
            if tasks[idx].status == .failed {
                // Older versions saved only the HTTP error and the original parallel segments.
                if tasks[idx].errorMessage == "HTTP 错误 429" {
                    tasks[idx].rateLimit = DownloadRateLimit()
                }
                tasks[idx].rateLimit?.retries = 0
            }
            if tasks[idx].status == .failed,
               let err = tasks[idx].errorMessage?.lowercased(),
               err.contains("无法解码") || err.contains("decode") || err.contains("content-range") {
                // Clear stale/corrupted probe state (e.g. from previous gzip-encoded range response) so retry re-probes cleanly.
                if !tasks[idx].segments.isEmpty {
                    try? FileManager.default.removeItem(atPath: tasks[idx].tempFilePath)
                }
                tasks[idx].segments = []
                tasks[idx].segmentCount = 1
                tasks[idx].downloadedBytes = 0
                tasks[idx].totalBytes = -1
                tasks[idx].supportsRanges = false
            }
            tasks[idx].status = .queued
            tasks[idx].errorMessage = nil
            persistTasks()
            scheduleNext()
            onTaskStateChanged?()
        }
    }

    func pauseAll() {
        let indices = tasks.indices.filter { tasks[$0].status == .downloading || tasks[$0].status == .queued }
        guard !indices.isEmpty else { return }
        for index in indices { pauseTask(at: index) }
        persistTasks()
        onTaskStateChanged?()
    }

    func resumeAll() {
        for task in tasks where task.status == .paused || task.status == .failed {
            resume(id: task.id)
        }
    }

    func remove(id: UUID, deleteLocalFile: Bool = false) {
        activeWorkers[id]?.cancel()
        activeWorkers.removeValue(forKey: id)
        lastDownloadedSnapshot.removeValue(forKey: id)
        if let idx = tasks.firstIndex(where: { $0.id == id }) {
            let item = tasks[idx]
            // Until segments are prepared, the path is only a reservation.
            if item.status != .completed && !item.segments.isEmpty &&
                !reservedTempPaths(excludingID: id).contains(standardPath(item.tempFilePath)) {
                try? FileManager.default.removeItem(atPath: item.tempFilePath)
            }
            if deleteLocalFile, let finalPath = item.finalFilePath {
                try? FileManager.default.removeItem(atPath: finalPath)
            }
            tasks.remove(at: idx)
            persistTasks()
        }
        scheduleNext()
        onTaskStateChanged?()
    }

    func clearCompleted() {
        hasUnreadCompletion = false
        tasks.removeAll { $0.status == .completed }
        persistTasks()
        onTaskStateChanged?()
    }

    func clearUnreadCompletion() {
        guard hasUnreadCompletion else { return }
        hasUnreadCompletion = false
        onTaskStateChanged?()
    }

    private func duplicate(of item: DownloadTaskItem) -> DownloadTaskItem? {
        // Once resolved, URL identity takes precedence over differing filename guesses from redirect links.
        return DownloadDeduplicator.findDuplicate(
            urls: [item.url, item.finalURL].compactMap { $0 }, filename: item.finalURL == nil ? item.filename : nil,
            destinationDirectory: item.destinationDirectory, in: tasks, excludingID: item.id
        )
    }

    private func scheduleNext() {
        let runningCount = activeWorkers.count
        guard runningCount < maxConcurrentDownloads else { return }
        let slots = maxConcurrentDownloads - runningCount
        let queued = tasks.filter { $0.status == .queued && $0.retryAt == nil }.prefix(slots)
        for item in queued {
            startWorker(for: item.id)
        }
    }

    private func startWorker(for id: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[idx].status = .downloading
        tasks[idx].errorMessage = nil
        let taskSnapshot = tasks[idx]
        lastDownloadedSnapshot[id] = taskSnapshot.downloadedBytes
        persistTasks()

        let runID = UUID()
        let worker = ActiveDownloadWorker(
            runID: runID,
            task: taskSnapshot,
            desiredSegments: taskSnapshot.rateLimit == nil ? segmentsPerDownload : 1,
            onProbed: { [weak self] probed, proceed in
                DispatchQueue.main.async {
                    guard let self, self.activeWorkers[id]?.runID == runID,
                          let i = self.tasks.firstIndex(where: { $0.id == id }) else {
                        proceed(nil)
                        return
                    }
                    if self.duplicate(of: probed) != nil {
                        proceed(nil)
                        self.remove(id: id)
                        return
                    }
                    // Publish the resolved URL and reserve the path before another probe can win.
                    var accepted = probed
                    if probed.segments.isEmpty && (probed.filename != self.tasks[i].filename ||
                        FileManager.default.fileExists(atPath: probed.tempFilePath)) {
                        accepted.tempFilePath = self.uniqueTempPath(
                            directory: probed.destinationDirectory, filename: probed.filename, excludingID: id
                        )
                    }
                    self.tasks[i] = accepted
                    proceed(accepted)
                }
            },
            onUpdate: { [weak self] updated in
                DispatchQueue.main.async {
                    guard let self, self.activeWorkers[id]?.runID == runID,
                          let i = self.tasks.firstIndex(where: { $0.id == id }) else { return }
                    let currentSpeed = self.tasks[i].speedBytesPerSec
                    self.tasks[i] = updated
                    self.tasks[i].speedBytesPerSec = currentSpeed
                }
            },
            onComplete: { [weak self] finished in
                DispatchQueue.main.async {
                    guard let self, self.activeWorkers[id]?.runID == runID else { return }
                    // A redirected 429 finishes before the normal probe gate; reserve its resolved identity now.
                    if finished.retryAt != nil, self.duplicate(of: finished) != nil {
                        if let i = self.tasks.firstIndex(where: { $0.id == id }) { self.tasks[i] = finished }
                        self.remove(id: id)
                        return
                    }
                    self.activeWorkers.removeValue(forKey: id)
                    self.lastDownloadedSnapshot.removeValue(forKey: id)
                    if let i = self.tasks.firstIndex(where: { $0.id == id }) {
                        self.tasks[i] = finished
                        self.tasks[i].speedBytesPerSec = 0
                        if finished.status == .completed {
                            self.hasUnreadCompletion = true
                            self.onDownloadCompleted?(finished)
                        }
                    }
                    self.persistTasks()
                    self.scheduleNext()
                    self.onTaskStateChanged?()
                }
            }
        )
        activeWorkers[id] = worker
        worker.start()
    }

    // MARK: - Helpers

    private func inferFilename(from urlStr: String) -> String {
        if let url = URL(string: urlStr) {
            let last = url.lastPathComponent
            if !last.isEmpty && last != "/" {
                return last.removingPercentEncoding ?? last
            }
        }
        return "download_\(Int(Date().timeIntervalSince1970))"
    }

    func sanitizeFilename(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let cleaned = base.replacingOccurrences(of: "[/:\\\\*?\"<>|]", with: "_", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func standardPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL.path
    }

    private func reservedTempPaths(excludingID: UUID?) -> Set<String> {
        Set(tasks.compactMap { task in
            guard task.id != excludingID, task.status != .completed else { return nil }
            return standardPath(task.tempFilePath)
        })
    }

    private func uniqueTempPath(directory: String, filename: String, excludingID: UUID? = nil) -> String {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: directory, isDirectory: true)
        let reserved = reservedTempPaths(excludingID: excludingID)
        var n = 0
        while true {
            let suffix = n == 0 ? "" : " (\(n))"
            let path = dirURL.appendingPathComponent("\(filename)\(suffix).swdownload").path
            if !reserved.contains(standardPath(path)) && !fm.fileExists(atPath: path) { return path }
            n += 1
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = FileManager.default.fileExists(atPath: Self.launchAgentURL.path)
    }

    func updateLaunchAgent(enabled: Bool) {
        defer { refreshLaunchAtLogin() }
        let url = Self.launchAgentURL
        if enabled {
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>\(Self.bundleId)</string>
                <key>ProgramArguments</key>
                <array>
                    <string>/usr/bin/open</string>
                    <string>-g</string>
                    <string>-a</string>
                    <string>/Applications/SwiftDown.app</string>
                    <string>--args</string>
                    <string>--background</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>LimitLoadToSessionType</key>
                <string>Aqua</string>
            </dict>
            </plist>
            """
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? plist.write(to: url, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - Multi-Segment HTTP/HTTPS Worker

private final class ActiveDownloadWorker: NSObject, URLSessionDataDelegate {
    let runID: UUID
    private var taskItem: DownloadTaskItem
    private let desiredSegments: Int
    private let onProbed: (DownloadTaskItem, @escaping (DownloadTaskItem?) -> Void) -> Void
    private let onUpdate: (DownloadTaskItem) -> Void
    private let onComplete: (DownloadTaskItem) -> Void

    private let ioQueue = DispatchQueue(label: "com.personal.swiftdown.worker.io")
    private var fileHandle: FileHandle?
    private var session: URLSession?
    private var probeTask: URLSessionDataTask?
    private var taskSegmentMap: [Int: Int] = [:]
    private var cancelled = false
    private var finished = false
    private var hasRetriedFresh = false
    private var lastNotify = Date.distantPast

    init(
        runID: UUID,
        task: DownloadTaskItem,
        desiredSegments: Int,
        onProbed: @escaping (DownloadTaskItem, @escaping (DownloadTaskItem?) -> Void) -> Void,
        onUpdate: @escaping (DownloadTaskItem) -> Void,
        onComplete: @escaping (DownloadTaskItem) -> Void
    ) {
        self.runID = runID
        self.taskItem = task
        self.desiredSegments = max(1, min(16, desiredSegments))
        self.onProbed = onProbed
        self.onUpdate = onUpdate
        self.onComplete = onComplete
    }

    func start() {
        ioQueue.async { [weak self] in
            self?.probeAndLaunch()
        }
    }

    func cancel() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            self.session?.invalidateAndCancel()
            self.session = nil
            try? self.fileHandle?.close()
            self.fileHandle = nil
        }
    }

    private func buildRequest(url: URL, rangeHeader: String? = nil, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        req.httpMethod = method
        // Always disable transparent HTTP compression (gzip/br/deflate): CDNs such as dl.google.com
        // otherwise return Content-Encoding: gzip on Range requests, causing URLSession to fail
        // mid-stream segments with NSURLErrorCannotDecodeRawData (-1015) and corrupt byte offsets.
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let ua = taskItem.userAgent, !ua.isEmpty {
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
        } else {
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        }
        if let ref = taskItem.referrer, !ref.isEmpty {
            req.setValue(ref, forHTTPHeaderField: "Referer")
        }
        if let cookie = taskItem.cookies, !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        return req
    }

    private func isCompressedEncoding(_ http: HTTPURLResponse) -> Bool {
        guard let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !encoding.isEmpty else {
            return false
        }
        return encoding != "identity"
    }

    private func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let cr = header,
              let slash = cr.lastIndex(of: "/"),
              let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
              total > 0 else {
            return nil
        }
        return total
    }

    private func probeAndLaunch() {
        guard let url = URL(string: taskItem.finalURL ?? taskItem.url) else {
            fail("无效的下载链接")
            return
        }

        // If already probed and resuming with existing segments, continue directly!
        if !taskItem.segments.isEmpty && FileManager.default.fileExists(atPath: taskItem.tempFilePath) {
            authorizeTransfers(url: url, resuming: true)
            return
        }

        // After a throttled probe, spend the next request on the file itself.
        if taskItem.rateLimit != nil && taskItem.segments.isEmpty {
            prepareDownload(from: nil, url: url)
            return
        }

        // Inspect just the headers. A probe can itself be throttled or return the entire file.
        let session = makeSession()
        self.session = session
        let probe = session.dataTask(with: buildRequest(url: url, rangeHeader: "bytes=0-0"))
        probeTask = probe
        probe.resume()
    }

    private func prepareDownload(from probeResp: HTTPURLResponse?, url targetURL: URL) {
        taskItem.finalURL = targetURL.absoluteString
        if let http = probeResp {
            if http.statusCode >= 400 && http.statusCode != 416 {
                // Retry single-stream without Range header in case server rejects Range
                taskItem.supportsRanges = false
                taskItem.totalBytes = -1
            } else {
                updateFilename(from: http)
                if isCompressedEncoding(http) {
                    // Server ignored Accept-Encoding: identity; never split compressed streams across Range offsets.
                    taskItem.supportsRanges = false
                    taskItem.totalBytes = -1
                } else if http.statusCode == 206 {
                    taskItem.supportsRanges = true
                    if let total = parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range")) {
                        taskItem.totalBytes = total
                    }
                } else {
                    let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
                    taskItem.supportsRanges = acceptRanges.contains("bytes")
                    if http.expectedContentLength > 0 {
                        taskItem.totalBytes = http.expectedContentLength
                    }
                }
            }
        }

        authorizeTransfers(url: targetURL, resuming: false)
    }

    private func authorizeTransfers(url: URL, resuming: Bool) {
        onProbed(taskItem) { [weak self] accepted in
            self?.ioQueue.async { [weak self] in
                guard let self, !self.cancelled, !self.finished, let accepted else { return }
                self.taskItem = accepted
                if resuming {
                    self.beginSegmentTransfers(url: url)
                } else {
                    self.prepareTransfers(url: url)
                }
            }
        }
    }

    private func prepareTransfers(url targetURL: URL) {
        // The main queue reserved this path, including any file claimed during a 429 cooldown.
        do {
            try Data().write(to: URL(fileURLWithPath: taskItem.tempFilePath), options: .withoutOverwriting)
        } catch {
            fail("无法创建临时文件: \(error.localizedDescription)")
            return
        }

        let minMultiSize: Int64 = 2 * 1024 * 1024 // 2 MB
        if taskItem.supportsRanges && taskItem.totalBytes >= minMultiSize && desiredSegments > 1 {
            let count = desiredSegments
            let chunk = taskItem.totalBytes / Int64(count)
            var segs: [SegmentState] = []
            for i in 0..<count {
                let start = Int64(i) * chunk
                let end = (i == count - 1) ? (taskItem.totalBytes - 1) : (start + chunk - 1)
                segs.append(SegmentState(index: i, startByte: start, endByte: end, downloadedBytes: 0, completed: false))
            }
            taskItem.segments = segs
            taskItem.segmentCount = count
        } else {
            // Single stream segment (endByte == -1 means unknown length)
            let endByte = taskItem.totalBytes > 0 ? (taskItem.totalBytes - 1) : -1
            taskItem.segments = [SegmentState(index: 0, startByte: 0, endByte: endByte, downloadedBytes: 0, completed: false)]
            taskItem.segmentCount = 1
        }
        taskItem.downloadedBytes = 0
        onUpdate(taskItem)
        beginSegmentTransfers(url: targetURL)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        config.httpMaximumConnectionsPerHost = taskItem.rateLimit == nil ? max(8, desiredSegments + 2) : 1
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = ioQueue
        opQueue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: opQueue)
    }

    private func beginSegmentTransfers(url: URL) {
        do {
            let fh = try FileHandle(forUpdating: URL(fileURLWithPath: taskItem.tempFilePath))
            if taskItem.totalBytes > 0 && taskItem.segments.count > 1 {
                try fh.truncate(atOffset: UInt64(taskItem.totalBytes))
            }
            self.fileHandle = fh
        } catch {
            fail("无法打开临时文件: \(error.localizedDescription)")
            return
        }

        let session = makeSession()
        self.session = session
        startPendingSegments(in: session, url: url)
    }

    private func startPendingSegments(in session: URLSession, url: URL) {
        for seg in taskItem.segments where !seg.completed {
            // A sibling's 429 can arrive after the last write but before didComplete.
            if taskItem.supportsRanges && seg.endByte >= 0 && seg.downloadedBytes == seg.length {
                taskItem.segments[seg.index].completed = true
                continue
            }
            let rangeHeader: String?
            if taskItem.supportsRanges && seg.endByte >= 0 {
                rangeHeader = "bytes=\(seg.nextOffset)-\(seg.endByte)"
            } else if taskItem.supportsRanges && seg.downloadedBytes > 0 {
                rangeHeader = "bytes=\(seg.nextOffset)-"
            } else {
                // Single stream from 0
                if seg.downloadedBytes > 0 {
                    taskItem.segments[seg.index].downloadedBytes = 0
                    taskItem.downloadedBytes = 0
                }
                rangeHeader = nil
            }
            let req = buildRequest(url: url, rangeHeader: rangeHeader, method: "GET")
            let dt = session.dataTask(with: req)
            taskSegmentMap[dt.taskIdentifier] = seg.index
            dt.resume()
            // HTTP/2 can multiplex many requests on a single connection.
            if taskItem.rateLimit != nil { break }
        }

        if taskSegmentMap.isEmpty {
            finalizeDownload()
        }
    }

    // MARK: - URLSessionDataDelegate (runs on ioQueue)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !cancelled, !finished, session === self.session else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        if let http, http.statusCode == 429 {
            // Handle throttled probes before authorizing a transfer or creating a partial file.
            completionHandler(.cancel)
            handleRateLimit(http)
            return
        }
        if dataTask === probeTask {
            completionHandler(.cancel)
            probeTask = nil
            session.invalidateAndCancel()
            self.session = nil
            guard let url = response.url ?? dataTask.originalRequest?.url else {
                fail("无效的下载链接")
                return
            }
            prepareDownload(from: http, url: url)
            return
        }
        if let http {
            if http.statusCode >= 400 {
                completionHandler(.cancel)
                fail("HTTP 错误 \(http.statusCode)")
                return
            }

            let segIndex = taskSegmentMap[dataTask.taskIdentifier]
            let requestedOffset: Int64 = {
                guard let segIndex, segIndex < taskItem.segments.count else { return 0 }
                return taskItem.segments[segIndex].nextOffset
            }()

            // Compressed streams cannot be split across Range offsets.
            if isCompressedEncoding(http) && taskItem.segments.count > 1 {
                completionHandler(.cancel)
                restartClean(forceSingleStream: true)
                return
            }

            // Even the first segment cannot accept a full response in a multi-part file.
            if http.statusCode == 200 && (requestedOffset > 0 || taskItem.segments.count > 1) {
                completionHandler(.cancel)
                restartClean(forceSingleStream: true)
                return
            }

            if http.statusCode == 200 && taskItem.rateLimit != nil {
                // A direct GET after a 429 probe also supplies the file metadata.
                updateFilename(from: http)
                taskItem.supportsRanges = !isCompressedEncoding(http)
                    && http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
            }

            // The server's total differs from the original probe (e.g. stale gzip-probed size).
            if http.statusCode == 206,
               let serverTotal = parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range")),
               taskItem.totalBytes > 0,
               serverTotal != taskItem.totalBytes {
                completionHandler(.cancel)
                restartClean(forceSingleStream: false)
                return
            }

            if taskItem.totalBytes <= 0 && http.expectedContentLength > 0 {
                taskItem.totalBytes = http.expectedContentLength
            }
        }
        if taskItem.rateLimit != nil {
            // A direct, serial retry can redirect without a second probe. Check it before accepting bytes.
            taskItem.finalURL = response.url?.absoluteString ?? taskItem.finalURL
            onProbed(taskItem) { [weak self] accepted in
                guard let self else { completionHandler(.cancel); return }
                self.ioQueue.async {
                    guard !self.cancelled, !self.finished, self.session === session, let accepted else {
                        completionHandler(.cancel)
                        return
                    }
                    self.taskItem = accepted
                    completionHandler(.allow)
                }
            }
        } else {
            completionHandler(.allow)
        }
    }

    private func restartClean(forceSingleStream: Bool) {
        guard !cancelled, !finished else { return }
        if hasRetriedFresh {
            fail("服务器返回异常的分段数据，请重试")
            return
        }
        hasRetriedFresh = true

        // Tear down current tasks & stale partial file
        session?.invalidateAndCancel()
        session = nil
        taskSegmentMap.removeAll()
        try? fileHandle?.close()
        fileHandle = nil
        try? FileManager.default.removeItem(atPath: taskItem.tempFilePath)

        taskItem.segments = []
        taskItem.segmentCount = 1
        taskItem.downloadedBytes = 0
        taskItem.totalBytes = -1

        if forceSingleStream {
            taskItem.supportsRanges = false
            FileManager.default.createFile(atPath: taskItem.tempFilePath, contents: nil)
            taskItem.segments = [SegmentState(index: 0, startByte: 0, endByte: -1, downloadedBytes: 0, completed: false)]
            onUpdate(taskItem)
            if let url = URL(string: taskItem.finalURL ?? taskItem.url) {
                beginSegmentTransfers(url: url)
            } else {
                fail("无效的下载链接")
            }
        } else {
            taskItem.supportsRanges = false
            onUpdate(taskItem)
            probeAndLaunch()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cancelled, !finished, session === self.session, let segIndex = taskSegmentMap[dataTask.taskIdentifier], let fh = fileHandle else { return }
        guard segIndex < taskItem.segments.count else { return }

        let offset = UInt64(taskItem.segments[segIndex].nextOffset)
        do {
            try fh.seek(toOffset: offset)
            try fh.write(contentsOf: data)
            taskItem.segments[segIndex].downloadedBytes += Int64(data.count)
            taskItem.downloadedBytes = taskItem.segments.reduce(0) { $0 + $1.downloadedBytes }

            let now = Date()
            if now.timeIntervalSince(lastNotify) >= 0.15 {
                lastNotify = now
                onUpdate(taskItem)
            }
        } catch {
            fail("写入文件失败: \(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !cancelled, !finished, session === self.session else { return }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            fail(task === probeTask ? "连接失败: \(error.localizedDescription)" : error.localizedDescription)
            return
        }

        guard let segIndex = taskSegmentMap.removeValue(forKey: task.taskIdentifier) else { return }
        taskItem.segments[segIndex].completed = true
        // Only consecutive throttles count toward the retry limit.
        taskItem.rateLimit?.retries = 0
        onUpdate(taskItem)

        if taskSegmentMap.isEmpty {
            guard let url = task.originalRequest?.url else {
                fail("无效的下载链接")
                return
            }
            startPendingSegments(in: session, url: url)
        }
    }

    private func finalizeDownload() {
        guard !finished else { return }
        try? fileHandle?.synchronize()
        try? fileHandle?.close()
        fileHandle = nil
        session?.finishTasksAndInvalidate()
        session = nil

        let fm = FileManager.default
        let destDirURL = URL(fileURLWithPath: taskItem.destinationDirectory, isDirectory: true)
        try? fm.createDirectory(at: destDirURL, withIntermediateDirectories: true)

        let uniqueDest = uniqueDestinationURL(directory: destDirURL, filename: taskItem.filename)
        do {
            try fm.moveItem(at: URL(fileURLWithPath: taskItem.tempFilePath), to: uniqueDest)
            finished = true
            if taskItem.totalBytes <= 0 {
                taskItem.totalBytes = taskItem.downloadedBytes
            }
            taskItem.filename = uniqueDest.lastPathComponent
            taskItem.finalFilePath = uniqueDest.path
            taskItem.status = .completed
            taskItem.completedAt = Date()
            taskItem.errorMessage = nil
            taskItem.rateLimit = nil
            onComplete(taskItem)
        } catch {
            fail("保存目标文件失败: \(error.localizedDescription)")
        }
    }

    private func handleRateLimit(_ response: HTTPURLResponse) {
        taskItem.finalURL = response.url?.absoluteString ?? taskItem.finalURL
        var limit = taskItem.rateLimit ?? DownloadRateLimit()
        let shouldRetry = limit.scheduleRetry(after: response.value(forHTTPHeaderField: "Retry-After"))
        taskItem.rateLimit = limit
        if shouldRetry {
            // Release the worker slot and checkpoint the file and all original range offsets.
            finishAttempt(status: .queued, message: nil)
        } else {
            fail("服务器限流 (HTTP 429)，请稍后重试")
        }
    }

    private func fail(_ message: String) {
        finishAttempt(status: .failed, message: message)
    }

    private func finishAttempt(status: DownloadStatus, message: String?) {
        guard !finished else { return }
        finished = true
        session?.invalidateAndCancel()
        session = nil
        probeTask = nil
        try? fileHandle?.close()
        fileHandle = nil
        taskItem.status = status
        taskItem.errorMessage = message
        onComplete(taskItem)
    }

    private func uniqueDestinationURL(directory: URL, filename: String) -> URL {
        let fm = FileManager.default
        var candidate = directory.appendingPathComponent(filename)
        if !fm.fileExists(atPath: candidate.path) { return candidate }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var n = 1
        while true {
            let nextName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    private func updateFilename(from response: HTTPURLResponse) {
        guard let header = response.value(forHTTPHeaderField: "Content-Disposition"),
              let name = parseContentDispositionFilename(header), !name.isEmpty else { return }
        taskItem.filename = name.replacingOccurrences(of: "[/:\\\\*?\"<>|]", with: "_", options: .regularExpression)
    }

    private func parseContentDispositionFilename(_ header: String) -> String? {
        // Prefer filename*=UTF-8''...
        if let range = header.range(of: "filename*=UTF-8''", options: .caseInsensitive) {
            let tail = String(header[range.upperBound...])
            let raw = tail.split(separator: ";").first.map(String.init) ?? tail
            return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).removingPercentEncoding
        }
        if let range = header.range(of: "filename=", options: .caseInsensitive) {
            let tail = String(header[range.upperBound...])
            let raw = tail.split(separator: ";").first.map(String.init) ?? tail
            return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        }
        return nil
    }
}
