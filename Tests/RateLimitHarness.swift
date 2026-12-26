import Foundation

// Run the same engine as the app, with all files under the test's temporary home.
@main @MainActor
struct RateLimitHarness {
    static func main() {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let url = CommandLine.arguments[2]
        let mode = CommandLine.arguments[3]
        if mode == "deadlines" {
            let now = Date(timeIntervalSince1970: 0)
            var limit = DownloadRateLimit()
            for header in [nil, "invalid", "Wed, 31 Dec 1969 23:59:59 GMT", nil] {
                guard limit.scheduleRetry(after: header, now: now), let retryAt = limit.retryAt else { return }
                print(Int(retryAt.timeIntervalSince(now)))
            }
            limit = DownloadRateLimit()
            guard limit.scheduleRetry(after: "Thu, 01 Jan 1970 00:01:00 GMT", now: now),
                  let retryAt = limit.retryAt else { return }
            print(Int(retryAt.timeIntervalSince(now)))
            return
        }
        let engine = DownloadEngine(tasksFileURL: directory.appendingPathComponent("tasks.json"))
        engine.maxConcurrentDownloads = 1
        engine.segmentsPerDownload = 2
        if mode == "legacy" {
            guard let task = engine.tasks.first, task.status == .failed else {
                print("Failed to load legacy task")
                return
            }
            engine.resume(id: task.id)
        } else {
            engine.enqueue(DownloadRequestPayload(url: url, filename: "file.bin", referrer: nil,
                                                 cookies: nil, userAgent: nil, totalBytes: nil,
                                                 destinationDirectory: directory.path))
        }

        while true {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            guard let task = engine.tasks.first else { continue }
            precondition(engine.hasUnreadCompletion == engine.tasks.contains { $0.status == .completed })
            if mode == "queue", task.retryAt != nil, engine.tasks.count == 1 {
                engine.enqueue(DownloadRequestPayload(url: url + "/next", filename: "next.bin", referrer: nil,
                                                     cookies: nil, userAgent: nil, totalBytes: nil,
                                                     destinationDirectory: directory.path))
            }
            if mode == "pause", task.status == .queued, let retryAt = task.retryAt {
                engine.pause(id: task.id)
                RunLoop.main.run(until: retryAt.addingTimeInterval(0.75))
                print(engine.tasks.first?.status.rawValue ?? "missing")
                return
            }
            if task.status == .completed || task.status == .failed {
                print(task.errorMessage ?? task.status.rawValue)
                return
            }
        }
    }
}
