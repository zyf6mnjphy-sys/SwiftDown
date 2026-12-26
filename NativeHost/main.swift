import Foundation
import Darwin

// Chrome Native Messaging Host for SwiftDown.
// Implements the exact Free Download Manager (org.freedownloadmanager.fdm5.cnh)
// persistent stdio Native Messaging v2 protocol using POSIX read/write.

let supportDir: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/SwiftDown", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}()

let fdmSettingsFile = supportDir.appendingPathComponent("fdm-settings.json")
let logFile = supportDir.appendingPathComponent("native-host.log")

func logLine(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] \(msg)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFile.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logFile.path),
               let sz = attrs[.size] as? Int, sz > 256_000 {
                try? data.write(to: logFile, options: .atomic)
                return
            }
            if let fh = try? FileHandle(forWritingTo: logFile) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
                try? fh.close()
                return
            }
        }
        try? data.write(to: logFile, options: .atomic)
    }
}

func defaultFdmSettings() -> [String: Any] {
    return [
        "browser": [
            "menu": [
                "dllink": "1",
                "dlall": "1",
                "dlselected": "1",
                "dlpage": "0",
                "dlvideo": "0",
                "dlYtChannel": "0"
            ],
            "monitor": [
                "enable": "1",
                "allowDownload": "1",
                "skipSmallerThan": "0",
                "skipExtensions": "pls m3u",
                "catchExtensions": "",
                "skipServersEnabled": "0",
                "skipServers": "",
                "skipIfKeyPressed": "0",
                "video": [
                    "enable": "0",
                    "enableSnifferDll": "0",
                    "showButton": "0"
                ]
            ]
        ],
        "locale": ""
    ]
}

func loadFdmSettings() -> [String: Any] {
    if let data = try? Data(contentsOf: fdmSettingsFile),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       obj["browser"] != nil {
        return obj
    }
    return defaultFdmSettings()
}

func saveFdmSettings(_ settings: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted]) {
        try? data.write(to: fdmSettingsFile, options: .atomic)
    }
}

func readExactPOSIX(_ count: Int) -> Data? {
    var result = Data(count: count)
    var totalRead = 0
    let ok = result.withUnsafeMutableBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return false }
        while totalRead < count {
            let n = Darwin.read(STDIN_FILENO, base.advanced(by: totalRead), count - totalRead)
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                return false // EOF
            } else {
                if errno == EINTR { continue }
                return false
            }
        }
        return true
    }
    return ok ? result : nil
}

func writeAllPOSIX(_ data: Data) {
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var totalWritten = 0
        while totalWritten < data.count {
            let n = Darwin.write(STDOUT_FILENO, base.advanced(by: totalWritten), data.count - totalWritten)
            if n > 0 {
                totalWritten += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}

func readNativeMessage() -> Data? {
    guard let lenData = readExactPOSIX(4) else { return nil }
    let length = lenData.withUnsafeBytes { $0.load(as: UInt32.self) }.littleEndian
    guard length > 0 && length < 20_000_000 else { return nil }
    return readExactPOSIX(Int(length))
}

func writeNativeMessage(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    var len = UInt32(data.count).littleEndian
    var packet = Data(bytes: &len, count: 4)
    packet.append(data)
    writeAllPOSIX(packet)
}

func httpRequest(method: String, path: String, body: Data? = nil, timeout: TimeInterval = 2.5) -> (Int, Data?) {
    guard let url = URL(string: "http://127.0.0.1:17823\(path)") else { return (0, nil) }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    if let body {
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let sem = DispatchSemaphore(value: 0)
    var statusCode = 0
    var respData: Data?
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
        respData = data
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 0.5)
    return (statusCode, respData)
}

func ensureAppRunning() -> Bool {
    if httpRequest(method: "GET", path: "/health", timeout: 0.6).0 == 200 {
        return true
    }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-g", "-a", "/Applications/SwiftDown.app", "--args", "--background"]
    try? task.run()
    task.waitUntilExit()

    for _ in 0..<30 {
        Thread.sleep(forTimeInterval: 0.15)
        if httpRequest(method: "GET", path: "/health", timeout: 0.5).0 == 200 {
            return true
        }
    }
    return false
}

func handleFdmCreateDownloads(_ dlDict: [String: Any]) -> Bool {
    guard let downloads = dlDict["downloads"] as? [[String: Any]], !downloads.isEmpty else {
        logLine("create_downloads: empty downloads list")
        return false
    }
    guard ensureAppRunning() else {
        logLine("create_downloads: failed to ensure SwiftDown.app running")
        return false
    }

    var anySucceeded = false
    var seen = Set<String>()
    for d in downloads {
        let urlStr = ["url", "originalUrl"].compactMap {
            (d[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.first { !$0.isEmpty } ?? ""
        if urlStr.isEmpty { continue }
        let key = String(urlStr.prefix { $0 != "#" })
        guard !seen.contains(key) else {
            logLine("create_downloads: skipped batch duplicate")
            continue
        }

        var payload: [String: Any] = ["url": urlStr]
        if let name = ["suggestedName", "filename"].compactMap({
            (d[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }).first(where: { !$0.isEmpty }) {
            payload["filename"] = name
        }
        if let ref = (d["httpReferer"] as? String) ?? (d["referrer"] as? String), !ref.isEmpty {
            payload["referrer"] = ref
        }
        if let cookies = (d["httpCookies"] as? String) ?? (d["cookies"] as? String), !cookies.isEmpty {
            payload["cookies"] = cookies
        }
        if let ua = d["userAgent"] as? String, !ua.isEmpty {
            payload["userAgent"] = ua
        }
        if let body = try? JSONSerialization.data(withJSONObject: payload) {
            let (code, data) = httpRequest(method: "POST", path: "/download", body: body, timeout: 4.0)
            let response = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let skipped = response?["skipped"] as? Bool ?? false
            logLine("create_downloads -> POST /download HTTP \(code) skipped=\(skipped)")
            if code == 200 {
                seen.insert(key)
                anySucceeded = true
            }
        }
    }
    return anySucceeded
}

logLine("swiftdown-native-host started (args=\(CommandLine.arguments.joined(separator: " ")))")

while let msgData = readNativeMessage() {
    // The persistent stdio loop has no AppKit run loop to drain Foundation objects.
    autoreleasepool {
        handleNativeMessage(msgData)
    }
}

func handleNativeMessage(_ msgData: Data) {
    guard let json = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any] else {
        return
    }

    let idVal: Any = json["id"] ?? ""
    let msgType = (json["type"] as? String) ?? ""

    if msgType != "network_request_notification" {
        logLine("recv type=\(msgType) id=\(idVal)")
    }

    switch msgType {
    case "handshake":
        writeNativeMessage([
            "id": idVal,
            "type": "handshake",
            "error": "",
            "result": "",
            "version": "6.34.3.6948",
            "bt": false,
            "yt": false
        ])

    case "ui_strings":
        writeNativeMessage([
            "id": idVal,
            "type": "ui_strings",
            "error": "",
            "strings": [
                "dlbyfdm": "使用 SwiftDown 下载",
                "dllink": "使用 SwiftDown 下载",
                "dlall": "全部使用 SwiftDown 下载",
                "dlselected": "使用 SwiftDown 下载所选",
                "dlpage": "使用 SwiftDown 下载网页",
                "dlvideo": "使用 SwiftDown 下载视频",
                "dlYtChannel": "下载频道"
            ]
        ])

    case "query_settings":
        writeNativeMessage([
            "id": idVal,
            "type": "query_settings",
            "error": "",
            "result": "",
            "settings": loadFdmSettings()
        ])

    case "post_settings":
        if let incoming = json["post_settings"] as? [String: Any] {
            saveFdmSettings(incoming)
        }
        writeNativeMessage([
            "id": idVal,
            "type": "post_settings",
            "error": "",
            "result": ""
        ])

    case "key_state":
        writeNativeMessage([
            "id": idVal,
            "type": "key_state",
            "error": "",
            "pressed": false
        ])

    case "create_downloads":
        let dlDict = (json["create_downloads"] as? [String: Any]) ?? [:]
        let accepted = handleFdmCreateDownloads(dlDict)
        writeNativeMessage([
            "id": idVal,
            "type": "create_downloads",
            "error": accepted ? "" : "swiftdown_unavailable",
            "result": accepted ? "1" : "0"
        ])

    case "fdm_json_task":
        if let innerStr = json["json"] as? String,
           let innerData = innerStr.data(using: .utf8),
           let innerObj = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any],
           let innerType = innerObj["type"] as? String,
           innerType == "optionsClick" {
            if ensureAppRunning() {
                _ = httpRequest(method: "POST", path: "/open")
            }
        }
        writeNativeMessage([
            "id": idVal,
            "type": "fdm_json_task",
            "error": "",
            "result": ""
        ])

    case "shutdown":
        writeNativeMessage([
            "id": idVal,
            "type": "shutdown",
            "error": "",
            "result": ""
        ])
        logLine("shutdown cleanly")
        exit(0)

    default:
        if let idStr = idVal as? String, !idStr.isEmpty {
            writeNativeMessage([
                "id": idVal,
                "type": msgType,
                "error": "",
                "result": ""
            ])
        } else if let idNum = idVal as? Int, idNum != 0 {
            writeNativeMessage([
                "id": idVal,
                "type": msgType,
                "error": "",
                "result": ""
            ])
        }
    }
}

logLine("swiftdown-native-host EOF exit")
