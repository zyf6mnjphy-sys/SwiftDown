import Foundation

enum DownloadStatus: String, Codable {
    case queued
    case downloading
    case paused
    case completed
    case failed
}

struct SegmentState: Codable, Identifiable {
    let index: Int
    let startByte: Int64
    let endByte: Int64
    var downloadedBytes: Int64
    var completed: Bool

    var id: Int { index }
    var length: Int64 { endByte - startByte + 1 }
    var nextOffset: Int64 { startByte + downloadedBytes }
}

// Keep the cooldown and single-connection mode across pauses and app restarts.
struct DownloadRateLimit: Codable {
    var retries = 0
    var retryAt: Date?

    mutating func scheduleRetry(after header: String?, now: Date = Date()) -> Bool {
        let backoff: [TimeInterval] = [5, 10, 20, 40]
        retryAt = Self.serverDeadline(header, now: now)
        guard backoff.indices.contains(retries) else { return false }
        if retryAt == nil {
            retryAt = now.addingTimeInterval(backoff[retries])
        }
        retries += 1
        return true
    }

    private static func serverDeadline(_ header: String?, now: Date) -> Date? {
        guard let value = header?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let seconds = UInt(value) {
            return min(Date.distantFuture, now.addingTimeInterval(max(1, TimeInterval(seconds))))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = formatter.date(from: value), date > now else { return nil }
        return date
    }
}

struct DownloadTaskItem: Codable, Identifiable {
    let id: UUID
    var url: String
    var finalURL: String?
    var filename: String
    var destinationDirectory: String
    var tempFilePath: String
    var finalFilePath: String?
    var referrer: String?
    var cookies: String?
    var userAgent: String?
    var totalBytes: Int64
    var downloadedBytes: Int64
    var supportsRanges: Bool
    var segmentCount: Int
    var segments: [SegmentState]
    var status: DownloadStatus
    var errorMessage: String?
    var rateLimit: DownloadRateLimit?
    var createdAt: Date
    var completedAt: Date?

    // Ephemeral runtime metrics (not persisted)
    var speedBytesPerSec: Double = 0

    enum CodingKeys: String, CodingKey {
        case id, url, finalURL, filename, destinationDirectory, tempFilePath, finalFilePath
        case referrer, cookies, userAgent, totalBytes, downloadedBytes, supportsRanges
        case segmentCount, segments, status, errorMessage, rateLimit, createdAt, completedAt
    }

    var retryAt: Date? {
        status == .queued ? rateLimit?.retryAt : nil
    }

    var retryMessage: String? {
        guard let retryAt else { return nil }
        let today = Calendar.current.isDateInToday(retryAt)
        let time = retryAt.formatted(date: today ? .omitted : .numeric, time: .standard)
        return "HTTP 429 · \(time) 自动重试"
    }

    var connectionCount: Int {
        rateLimit == nil ? segmentCount : 1
    }

    var progress: Double {
        guard totalBytes > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }

    var etaSeconds: Double? {
        guard status == .downloading, totalBytes > 0, speedBytesPerSec > 10 else { return nil }
        let remain = max(0, totalBytes - downloadedBytes)
        return Double(remain) / speedBytesPerSec
    }
}

struct DownloadRequestPayload: Codable {
    let url: String
    let filename: String?
    let referrer: String?
    let cookies: String?
    let userAgent: String?
    let totalBytes: Int64?
    let destinationDirectory: String?
}

enum ByteFormat {
    static func size(_ bytes: Int64) -> String {
        if bytes < 0 { return "未知大小" }
        let b = Double(bytes)
        if b >= 1_073_741_824 { return String(format: "%.2f GB", b / 1_073_741_824) }
        if b >= 1_048_576 { return String(format: "%.2f MB", b / 1_048_576) }
        if b >= 1024 { return String(format: "%.1f KB", b / 1024) }
        return "\(bytes) B"
    }

    static func speed(_ bps: Double) -> String {
        if bps < 1 { return "0 B/s" }
        if bps >= 1_048_576 { return String(format: "%.2f MB/s", bps / 1_048_576) }
        if bps >= 1024 { return String(format: "%.1f KB/s", bps / 1024) }
        return String(format: "%.0f B/s", bps)
    }

    static func eta(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite else { return "—" }
        let s = Int(seconds)
        if s < 60 { return "\(max(1, s))秒" }
        if s < 3600 { return "\(s / 60)分\(s % 60)秒" }
        return "\(s / 3600)时\((s % 3600) / 60)分"
    }
}
