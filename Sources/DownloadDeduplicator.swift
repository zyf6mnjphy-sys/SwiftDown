import Foundation

enum DownloadDeduplicator {
    private static let signatureParameters: Set<String> = [
        "sig", "se", "st", "sp", "sr", "sv", "spr", "skoid", "sktid", "skt", "ske",
        "sks", "skv", "si", "sip", "jwt",
        "x-amz-signature", "x-amz-date", "x-amz-expires", "x-amz-credential",
        "x-amz-security-token", "x-amz-signedheaders", "x-amz-algorithm", "awsaccesskeyid",
        "x-goog-algorithm", "x-goog-credential", "x-goog-date", "x-goog-expires",
        "x-goog-signedheaders", "x-goog-signature", "x-goog-security-token",
        "googleaccessid", "signature", "expires", "policy", "key-pair-id", "ossaccesskeyid",
        "security-token", "x-oss-signature", "x-oss-signature-version", "x-oss-credential",
        "x-oss-date", "x-oss-expires", "x-oss-additional-headers", "x-oss-security-token",
        "q-signature", "q-key-time", "q-sign-time", "q-ak", "q-sign-algorithm",
        "q-header-list", "q-url-param-list", "x-cos-security-token"
    ]

    // Matching keys only. Preserve the original URL (including its signature) for transport.
    private struct Keys {
        let exact: String
        let signed: String

        init(_ raw: String) {
            let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var parts = URLComponents(string: url) else {
                exact = url
                signed = url
                return
            }
            parts.fragment = nil
            parts.scheme = parts.scheme?.lowercased()
            parts.host = parts.host?.lowercased()
            if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) {
                parts.port = nil
            }
            let query = (parts.queryItems ?? []).sorted {
                if $0.name != $1.name { return $0.name < $1.name }
                guard let lhs = $0.value, let rhs = $1.value else { return $1.value != nil }
                return lhs < rhs
            }
            parts.queryItems = query.isEmpty ? nil : query
            exact = parts.string ?? url
            let content = query.filter {
                let name = $0.name.lowercased()
                return !signatureParameters.contains(name)
            }
            parts.queryItems = content.isEmpty ? nil : content
            signed = parts.string ?? url
        }
    }

    static func exactNormalizedKey(for url: String) -> String { Keys(url).exact }
    static func canonicalSignedURLKey(for url: String) -> String { Keys(url).signed }

    private static func baseName(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        let base = name.replacingOccurrences(of: #" \([0-9]+\)(?=\.[^.]+$|$)"#, with: "", options: .regularExpression)
        return base.range(of: #"^download_[0-9]+$"#, options: .regularExpression) == nil ? base : nil
    }

    static func findDuplicate(
        urls: [String], filename: String?, destinationDirectory: String,
        in tasks: [DownloadTaskItem], excludingID: UUID? = nil,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> DownloadTaskItem? {
        let keys = urls.map(Keys.init)
        let directory = URL(fileURLWithPath: destinationDirectory, isDirectory: true).standardizedFileURL.path
        let name = baseName(filename)
        return tasks.first { task in
            guard task.id != excludingID, task.status != .failed,
                  URL(fileURLWithPath: task.destinationDirectory, isDirectory: true).standardizedFileURL.path == directory else {
                return false
            }
            let matches = [task.url, task.finalURL].compactMap { $0 }.contains { url in
                let existing = Keys(url)
                return keys.contains { key in
                    if key.exact == existing.exact { return true }
                    guard key.signed == existing.signed else { return false }
                    if let name, let other = baseName(task.filename) { return name == other }
                    return true
                }
            }
            guard matches else { return false }
            if task.status == .completed {
                guard let path = task.finalFilePath, !path.isEmpty else { return false }
                return fileExists(path)
            }
            return true
        }
    }
}
