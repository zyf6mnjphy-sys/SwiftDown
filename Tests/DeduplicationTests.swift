import AppKit

@main @MainActor
struct DeduplicationTests {
    static var tasksFileURL: URL {
        URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).appendingPathComponent("tasks.json")
    }

    static func waitUntil(_ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            precondition(Date() < deadline, "Timed out at line \(line)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func request(_ url: String, _ name: String? = nil) -> DownloadRequestPayload {
        DownloadRequestPayload(url: url, filename: name, referrer: nil, cookies: nil,
                               userAgent: nil, totalBytes: nil, destinationDirectory: nil)
    }

    static func rules(_ engine: DownloadEngine) throws {
        typealias D = DownloadDeduplicator
        let key = D.exactNormalizedKey(for:)
        precondition(key(" HTTPS://Example.com:443/a?b=2&a=z&a=1#x\n") == key("https://example.com/a?a=1&b=2&a=z"))
        precondition(key("http://EXAMPLE.COM:80/a") == key("http://example.com/a"))
        precondition(key("https://example.com:80/a") != key("https://example.com/a"))
        let signed = D.canonicalSignedURLKey(for:)
        let asset = "https://release-assets.githubusercontent.com/release/asset"
        let github = asset + "?se=1&skt=2&ske=3&sig=abc&jwt=token&rscd=file"
        precondition(signed(github) == signed(asset + "?SIG=x&rscd=file"))
        let s3 = "https://bucket.s3.amazonaws.com/report"
        for query in ["X-Amz-Date=now&X-Amz-Signature=a&X-Amz-Security-Token=b&X-Amz-Credential=c",
                      "X-Goog-Date=now&X-Goog-Signature=b", "Signature=a&Expires=1&Key-Pair-Id=b",
                      "q-ak=a&q-signature=b&q-sign-time=1&x-cos-security-token=token",
                      "OSSAccessKeyId=foo&Signature=bar&security-token=token",
                      "x-oss-signature=a&x-oss-signature-version=OSS4-HMAC-SHA256&x-oss-credential=b&x-oss-date=now&x-oss-expires=60&x-oss-additional-headers=host&x-oss-security-token=c"] {
            precondition(signed(s3 + "?" + query) == s3)
        }
        for name in ["id", "file", "filename", "path", "sha256", "v", "version", "versionId", "generation",
                     "x-goog-generation", "rscd", "response-content-disposition"] {
            precondition(signed(s3 + "?\(name)=a&sig=1") != signed(s3 + "?\(name)=b&sig=2"))
        }

        engine.maxConcurrentDownloads = 0
        var added = 0
        engine.onNewDownloadAdded = { _ in added += 1 }
        let name = "review-report-1.pdf"
        guard case .enqueued(var task) = engine.enqueue(request(github, name)) else { fatalError() }
        let rotated = asset + "?rscd=file&sig=second"
        func matches(_ url: String, _ filename: String?, _ dir: String = ".", excluding: UUID? = nil) -> Bool {
            D.findDuplicate(urls: [url], filename: filename, destinationDirectory: engine.downloadDirectory + "/" + dir,
                            in: [task], excludingID: excluding) != nil
        }
        for status in [DownloadStatus.queued, .downloading, .paused] {
            task.status = status
            precondition(matches(github + "#fragment", "custom.pdf"))
            precondition(matches(rotated, "review-report-1 (2).pdf"))
            precondition(matches(rotated, "download_123"))
            precondition(matches(rotated, " \t\n"))
            precondition(!matches(rotated, "review-report-2.pdf"))
            precondition(!matches(rotated, name, "other"))
            precondition(!matches(rotated, name, excluding: task.id))
            precondition(!matches(asset + "2?rscd=file", name))
        }
        task.finalURL = s3 + "?X-Amz-Signature=1"
        precondition(matches(s3 + "?X-Amz-Signature=2", name))
        task.status = .failed
        precondition(!matches(github, name))
        task.status = .completed
        precondition(!matches(github, name))
        let file = URL(fileURLWithPath: engine.downloadDirectory).appendingPathComponent(name)
        task.finalFilePath = file.path
        try Data([1]).write(to: file)
        engine.tasks = [task]
        guard case .skippedDuplicate(let old) = engine.enqueue(request(rotated, name)) else { fatalError() }
        guard case .skippedDuplicate = engine.enqueue(request(rotated)) else { fatalError() }
        precondition(old.id == task.id && added == 1 && engine.tasks.count == 1)
        precondition(!FileManager.default.fileExists(atPath: task.tempFilePath))
        try FileManager.default.removeItem(at: file)
        guard case .enqueued = engine.enqueue(request(github, name)) else { fatalError() }
        engine.tasks[0].status = .failed
        guard case .enqueued = engine.enqueue(request(github, name)) else { fatalError() }
        precondition(added == 3)
        precondition(engine.tasks[0].tempFilePath != engine.tasks[1].tempFilePath)
        let shared = engine.tasks[0].tempFilePath
        engine.tasks[1].tempFilePath = shared
        engine.tasks[1].segments = [SegmentState(index: 0, startByte: 0, endByte: 2, downloadedBytes: 1, completed: false)]
        try Data([42]).write(to: URL(fileURLWithPath: shared))
        engine.remove(id: engine.tasks[1].id)
        precondition(FileManager.default.fileExists(atPath: shared))
    }

    static func filenamesAndRetries(_ engine: DownloadEngine) throws {
        engine.maxConcurrentDownloads = 0
        for (index, name) in [nil, "", " \t\r\n"].enumerated() {
            let url = "https://example.invalid/fallback\(index)%20file.zip?sig=first"
            guard case .enqueued(let item) = engine.enqueue(request(" \(url)\n", name)) else { fatalError() }
            precondition(item.filename == "fallback\(index) file.zip")
            precondition(item.url == url && !item.tempFilePath.contains("download_"))
            for empty: String? in [nil, "", " \t\n"] {
                guard case .skippedDuplicate(let existing) = engine.enqueue(request(
                    url.replacingOccurrences(of: "sig=first", with: "sig=rotated"), empty
                )) else { fatalError() }
                precondition(existing.id == item.id)
            }
        }
        precondition(engine.tasks.count == 3 && !engine.hasUnreadCompletion)
        let original = engine.tasks[0]
        engine.tasks[0].status = .failed
        guard case .enqueued(let replacement) = engine.enqueue(request(original.url)) else { fatalError() }
        engine.resume(id: original.id)
        precondition(engine.tasks.first { $0.id == original.id }?.status == .failed)
        engine.remove(id: replacement.id)
        engine.resume(id: original.id)
        precondition(engine.tasks.first { $0.id == original.id }?.status == .queued)

        engine.tasks[0].status = .failed
        guard case .enqueued(let completed) = engine.enqueue(request(original.url)) else { fatalError() }
        let file = URL(fileURLWithPath: engine.downloadDirectory).appendingPathComponent(completed.filename)
        try Data([1]).write(to: file)
        engine.tasks[0].status = .completed
        engine.tasks[0].finalFilePath = file.path
        engine.resume(id: original.id)
        precondition(engine.tasks.first { $0.id == original.id }?.status == .failed)
        try FileManager.default.removeItem(at: file)
        engine.resume(id: original.id)
        precondition(engine.tasks.first { $0.id == original.id }?.status == .queued)
        precondition(!engine.hasUnreadCompletion)
    }

    static func transfers(_ engine: DownloadEngine, base: String) throws {
        var completions = 0
        engine.onDownloadCompleted = { item in
            precondition(item.status == .completed && engine.hasUnreadCompletion)
            completions += 1
        }
        engine.enqueue(request(base + "/bad"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.first?.status == .failed && !engine.hasUnreadCompletion)
        engine.remove(id: engine.tasks[0].id)
        engine.enqueue(request(base + "/one"))
        engine.enqueue(request(base + "/two"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.count == 1 && completions == 1 && engine.hasUnreadCompletion)
        let item = engine.tasks[0]
        precondition(item.filename == "asset.bin")
        let files = try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory)
        precondition(files == [item.filename])
        let data = try Data(contentsOf: URL(fileURLWithPath: item.finalFilePath!))
        precondition(data == Data("SwiftDown".utf8))
        waitUntil {
            guard let data = try? Data(contentsOf: tasksFileURL),
                  let saved = try? JSONDecoder().decode([DownloadTaskItem].self, from: data) else { return false }
            return saved.count == 1 && saved.first?.status == .completed
        }
        let restarted = DownloadEngine(tasksFileURL: tasksFileURL)
        precondition(restarted.tasks.count == 1 && !restarted.hasUnreadCompletion)
        engine.clearUnreadCompletion()
        precondition(!engine.hasUnreadCompletion)
        engine.enqueue(request(base + "/other"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.hasUnreadCompletion && completions == 2)
        engine.clearCompleted()
        precondition(engine.tasks.isEmpty && !engine.hasUnreadCompletion)
        guard case .enqueued = engine.enqueue(request(base + "/other")) else { fatalError() }
        waitUntil { engine.activeCount == 0 }
        precondition(completions == 3)
        engine.clearCompleted()
        engine.enqueue(request(base + "/short-a"))
        engine.enqueue(request(base + "/short-b"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.count == 1 && completions == 4)
        engine.enqueue(request(base + "/archive-a.zip"))
        engine.enqueue(request(base + "/archive-b.zip"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.count == 2 && completions == 5)
        let completedFiles = Set(try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory))

        // Cached segments must pass the redirect check too, without issuing a second transfer.
        engine.maxConcurrentDownloads = 0
        guard case .enqueued(let cached) = engine.enqueue(request(base + "/stale-resume.bin")) else { fatalError() }
        engine.tasks[0].finalURL = base + "/archive?sig=cached"
        engine.tasks[0].status = .failed
        engine.tasks[0].segments = [SegmentState(index: 0, startByte: 0, endByte: 7, downloadedBytes: 1, completed: false)]
        engine.tasks[0].totalBytes = 8
        engine.tasks[0].downloadedBytes = 1
        try Data([83]).write(to: URL(fileURLWithPath: cached.tempFilePath))
        engine.resume(id: cached.id)
        precondition(engine.tasks[0].status == .failed)
        engine.tasks[0].status = .paused
        engine.maxConcurrentDownloads = 3
        engine.resume(id: cached.id)
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.count == 2 && completions == 5)
        precondition(!FileManager.default.fileExists(atPath: cached.tempFilePath))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory)
        precondition(Set(remaining) == completedFiles && !remaining.contains { $0.hasSuffix(".swdownload") })
    }

    static func limitedRedirects(_ engine: DownloadEngine, base: String) throws {
        var completions = 0
        engine.onDownloadCompleted = { _ in completions += 1 }
        engine.enqueue(request(base + "/limited-one.zip"))
        engine.enqueue(request(base + "/limited-two.zip"))
        waitUntil { engine.activeCount == 0 }
        precondition(engine.tasks.count == 1 && !engine.hasUnreadCompletion && completions == 0)
        let waiting = engine.tasks[0]
        let deadline = waiting.retryAt!
        precondition(deadline > Date() && waiting.connectionCount == 1 && waiting.retryMessage != nil)
        precondition(waiting.segments.isEmpty && !FileManager.default.fileExists(atPath: waiting.tempFilePath))
        for url in [waiting.url, base + "/limited-asset?sig=rotated"] {
            guard case .skippedDuplicate(let existing) = engine.enqueue(request(url)) else { fatalError() }
            precondition(existing.id == waiting.id)
        }
        waitUntil {
            guard let data = try? Data(contentsOf: tasksFileURL),
                  let saved = try? JSONDecoder().decode([DownloadTaskItem].self, from: data) else { return false }
            return saved.count == 1 && saved[0].retryAt == deadline
        }
        let restarted = DownloadEngine(tasksFileURL: tasksFileURL)
        precondition(restarted.tasks[0].status == .paused && !restarted.hasUnreadCompletion)
        precondition(restarted.tasks[0].rateLimit?.retryAt == deadline)
        engine.pause(id: waiting.id)
        engine.resume(id: waiting.id)
        precondition(engine.tasks[0].retryAt == deadline && engine.activeCount == 0)
        waitUntil { engine.tasks.first?.status == .completed }
        precondition(engine.tasks.count == 1 && completions == 1 && engine.hasUnreadCompletion)
        precondition(engine.tasks[0].filename == "limited-asset.bin" && engine.tasks[0].rateLimit == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory)
        precondition(files == ["limited-asset.bin"])
        let data = try Data(contentsOf: URL(fileURLWithPath: engine.tasks[0].finalFilePath!))
        precondition(data == Data("SwiftDown".utf8))
    }

    static func retryRedirect(_ engine: DownloadEngine, base: String) throws {
        var completions = 0
        engine.onDownloadCompleted = { _ in completions += 1 }
        engine.enqueue(request(base + "/asset?sig=original"))
        waitUntil { engine.tasks.first?.status == .completed }
        engine.clearUnreadCompletion()
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory))
        engine.enqueue(request(base + "/cooldown-redirect"))
        waitUntil { engine.tasks.first?.retryAt != nil }
        precondition(!engine.hasUnreadCompletion && completions == 1 && engine.activeCount == 0)
        waitUntil { engine.tasks.count == 1 && engine.activeCount == 0 }
        precondition(completions == 1 && !engine.hasUnreadCompletion)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: engine.downloadDirectory)
        precondition(Set(remaining) == files)
    }

    static func bitmap(_ icon: NSImage, scale: Int, dark: Bool, background: NSColor? = nil) -> NSBitmapImageRep {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(icon.size.width) * scale,
                                      pixelsHigh: Int(icon.size.height) * scale, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        let rect = NSRect(origin: .zero, size: icon.size)
        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        if icon.isTemplate {
            (dark ? NSColor.white : .black).setFill()
            rect.fill(using: .sourceAtop)
        }
        if let background {
            background.setFill()
            rect.fill(using: .destinationOver)
        }
        return bitmap
    }

    static func icons() {
        _ = NSApplication.shared
        precondition(AppDelegate.hubStatus(for: [])["standalone"] as? Bool == true)
        let delegate = AppDelegate()
        let button = NSButton()
        func render(_ speed: Double?, unread: Bool, dark: Bool) -> NSImage {
            button.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            delegate.updateStatusButton(button, speed: speed, unread: unread)
            precondition(button.toolTip == (unread ? "SwiftDown · 有已完成的下载" : "SwiftDown"))
            return button.image!
        }

        // Snapshot notifications must not replace an unchanged image. AppKit tints the idle template.
        let idle = render(nil, unread: false, dark: false)
        precondition(render(nil, unread: false, dark: true) === idle)
        let badge = render(nil, unread: true, dark: true)
        precondition(badge !== idle && render(nil, unread: true, dark: true) === badge)
        precondition(render(nil, unread: true, dark: false) !== badge)
        let active = render(1024, unread: false, dark: false)
        precondition(render(1025, unread: false, dark: false) === active)
        precondition(render(2048, unread: false, dark: false) !== active)

        for dark in [true, false] {
            var expectedRed = NSColor.black
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                expectedRed = NSColor.systemRed.usingColorSpace(.sRGB)!
            }
            for speed: Double? in [nil, 0, 98765, 52_428_800] {
                let plain = render(speed, unread: false, dark: dark)
                for unread in [false, true] {
                    let icon = render(speed, unread: unread, dark: dark)
                    precondition(icon.isTemplate == (speed == nil && !unread))
                    precondition(icon.size == plain.size && icon.size.height == 22)
                    precondition(speed == nil ? icon.size.width == 22 : icon.size.width >= 26)
                    for scale in [1, 2] {
                        let bitmap = bitmap(icon, scale: scale, dark: dark)
                        let baseline = self.bitmap(plain, scale: scale, dark: dark)
                        var red = 0
                        var foreground = 0
                        var keyline = 0
                        for x in 0..<bitmap.pixelsWide {
                            for y in 0..<bitmap.pixelsHigh {
                                let pixel = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                                if x < bitmap.pixelsWide - 9 * scale || y >= 9 * scale {
                                    let alpha = baseline.colorAt(x: x, y: y)!.alphaComponent
                                    precondition(abs(pixel.alphaComponent - alpha) < 0.01, "Badge changed the symbol geometry")
                                }
                                guard pixel.alphaComponent > 0.6 else { continue }
                                if pixel.redComponent > 0.7 && pixel.greenComponent < 0.5 {
                                    precondition(x > bitmap.pixelsWide / 2 && y < 9 * scale)
                                    red += 1
                                } else if x >= bitmap.pixelsWide - 8 * scale && y < 2 * scale && pixel.greenComponent > 0.8 {
                                    keyline += 1
                                } else if dark ? pixel.greenComponent > 0.8 : pixel.greenComponent < 0.2 {
                                    foreground += 1
                                }
                            }
                        }
                        precondition((red > 0) == unread && foreground > 0)
                        if !unread { continue }
                        precondition(red >= 10 * scale * scale && keyline > 0)
                        for background in [NSColor(white: 0.94, alpha: 1), NSColor(white: 0.08, alpha: 1),
                                           NSColor(calibratedRed: 0.55, green: 0.12, blue: 0.22, alpha: 1)] {
                            let composed = self.bitmap(icon, scale: scale, dark: dark, background: background)
                            let radius: CGFloat = speed == nil ? 3 : 2.75
                            let x = Int((icon.size.width - radius - 1) * CGFloat(scale))
                            let y = Int((radius + 1) * CGFloat(scale))
                            let center = composed.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                            precondition(center.alphaComponent == 1)
                            precondition(abs(center.redComponent - expectedRed.redComponent) < 0.02)
                            precondition(abs(center.greenComponent - expectedRed.greenComponent) < 0.02)
                            precondition(abs(center.blueComponent - expectedRed.blueComponent) < 0.02)
                        }
                    }
                }
            }
        }
    }

    static func main() throws {
        let args = CommandLine.arguments
        precondition(DownloadEngine.supportDir.path.hasPrefix(args[1] + "/"))
        let engine = DownloadEngine(tasksFileURL: tasksFileURL)
        engine.downloadDirectory = args[1] + "/Downloads"
        engine.maxConcurrentDownloads = 3
        switch args[2] {
        case "rules": try rules(engine)
        case "filenames": try filenamesAndRetries(engine)
        case "transfers": try transfers(engine, base: args[3])
        case "limited-redirects": try limitedRedirects(engine, base: args[3])
        case "retry-redirect": try retryRedirect(engine, base: args[3])
        case "icons": icons()
        case "bridge", "bridge-cooldown":
            engine.maxConcurrentDownloads = args[2] == "bridge" ? 0 : 1
            engine.onTaskStateChanged = { precondition(!engine.hasUnreadCompletion) }
            let bridge = LocalBridgeServer(engine: engine, onOpenWindow: {})
            bridge.start()
            waitUntil { engine.bridgeReady }
            print("ready")
            fflush(stdout)
            RunLoop.main.run()
        default: fatalError()
        }
    }
}
