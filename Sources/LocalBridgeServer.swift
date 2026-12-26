import Foundation
import Network

final class LocalBridgeServer {
    private let engine: DownloadEngine
    private let onOpenWindow: () -> Void
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.personal.swiftdown.bridge")

    init(engine: DownloadEngine, onOpenWindow: @escaping () -> Void) {
        self.engine = engine
        self.onOpenWindow = onOpenWindow
    }

    func start() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: DownloadEngine.bridgePort)!)
        do {
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    self?.engine.bridgeReady = (state == .ready)
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            l.start(queue: queue)
            self.listener = l
        } catch {
            DispatchQueue.main.async {
                self.engine.bridgeReady = false
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(conn: conn, buffer: Data())
    }

    private func receiveHTTPRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let data { acc.append(data) }

            let sep = Data("\r\n\r\n".utf8)
            if let headerEnd = acc.range(of: sep) {
                let headerData = acc.subdata(in: 0..<headerEnd.lowerBound)
                let bodyStart = headerEnd.upperBound
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = self.parseContentLength(headerText)
                let availableBody = acc.count - bodyStart

                if availableBody >= contentLength || isComplete {
                    let bodyData = acc.subdata(in: bodyStart..<min(acc.count, bodyStart + max(0, contentLength)))
                    self.dispatchHTTP(conn: conn, headerText: headerText, bodyData: bodyData)
                    return
                }
            }

            if isComplete {
                conn.cancel()
            } else {
                self.receiveHTTPRequest(conn: conn, buffer: acc)
            }
        }
    }

    private func parseContentLength(_ header: String) -> Int {
        for line in header.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(val) ?? 0
            }
        }
        return 0
    }

    private func dispatchHTTP(conn: NWConnection, headerText: String, bodyData: Data) {
        let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
        let path = parts.count > 1 ? String(parts[1]) : "/"

        if method == "OPTIONS" {
            sendJSON(conn: conn, status: "204 No Content", body: Data())
            return
        }

        switch (method, path) {
        case ("GET", "/health"):
            DispatchQueue.main.async {
                let payload: [String: Any] = [
                    "ok": true,
                    "app": "SwiftDown",
                    "port": Int(DownloadEngine.bridgePort),
                    "activeCount": self.engine.activeCount,
                    "totalSpeed": self.engine.totalSpeedBytesPerSec
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                self.sendJSON(conn: conn, status: "200 OK", body: data)
            }

        case ("GET", "/tasks"):
            DispatchQueue.main.async {
                let items: [[String: Any]] = self.engine.tasks.prefix(15).map { t in
                    [
                        "id": t.id.uuidString,
                        "filename": t.filename,
                        "url": t.url,
                        "status": t.status.rawValue,
                        "progress": t.progress,
                        "totalBytes": t.totalBytes,
                        "downloadedBytes": t.downloadedBytes,
                        "speedBytesPerSec": t.speedBytesPerSec,
                        "segmentCount": t.segmentCount
                    ]
                }
                let payload: [String: Any] = [
                    "ok": true,
                    "activeCount": self.engine.activeCount,
                    "totalSpeed": self.engine.totalSpeedBytesPerSec,
                    "tasks": items
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                self.sendJSON(conn: conn, status: "200 OK", body: data)
            }

        case ("POST", "/open"):
            DispatchQueue.main.async {
                self.onOpenWindow()
                let data = Data("{\"ok\":true}".utf8)
                self.sendJSON(conn: conn, status: "200 OK", body: data)
            }

        case ("POST", "/download"):
            guard let req = try? JSONDecoder().decode(DownloadRequestPayload.self, from: bodyData),
                  !req.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                sendJSON(conn: conn, status: "400 Bad Request", body: Data("{\"ok\":false,\"error\":\"Invalid download payload\"}".utf8))
                return
            }
            DispatchQueue.main.async {
                var result: [String: Any] = ["ok": true]
                let item: DownloadTaskItem
                switch self.engine.enqueue(req) {
                case .enqueued(let added):
                    item = added
                case .skippedDuplicate(let existing):
                    item = existing
                    result["skipped"] = true
                    result["duplicate"] = true
                }
                result["id"] = item.id.uuidString
                result["filename"] = item.filename
                // Accepted duplicates must not trigger the browser's fallback downloader.
                let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{\"ok\":true}".utf8)
                self.sendJSON(conn: conn, status: "200 OK", body: data)
            }

        default:
            sendJSON(conn: conn, status: "404 Not Found", body: Data("{\"ok\":false,\"error\":\"Not found\"}".utf8))
        }
    }

    private func sendJSON(conn: NWConnection, status: String, body: Data) {
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(headers.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
