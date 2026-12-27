import Foundation
import Network

/// Where the app keeps its data. Same layout idea as the Android app's private files folder.
enum MightyPaths {
    static var appSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var attachments: URL {
        let url = appSupport.appendingPathComponent("attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var notes: URL {
        appSupport.appendingPathComponent("notes.json")
    }

    static var pickedFile: URL {
        appSupport.appendingPathComponent("picked.file")
    }

    static var pickedName: URL {
        appSupport.appendingPathComponent("picked.name")
    }

    static var exportDir: URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func ensureFolders() {
        _ = appSupport
        _ = attachments
        _ = exportDir
    }

    static func sanitize(_ key: String) -> String {
        let cleaned = key.replacingOccurrences(
            of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression
        )
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "_" }
        return cleaned
    }

    static func attachmentURL(_ key: String) -> URL {
        attachments.appendingPathComponent(sanitize(key))
    }
}

/// Small HTTP server on the phone itself. It serves the bundled web app and saved attachments.
/// The page runs at http://127.0.0.1:<port>/ so browser storage (local notes, settings) is kept
/// between launches the same way a normal web page keeps it.
final class LocalServer {
    static let shared = LocalServer()
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "com.mightynotepad.server")
    private let webRoot: URL = Bundle.main.resourceURL!.appendingPathComponent("web", isDirectory: true)

    private let mimeTypes: [String: String] = [
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "js": "application/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "svg": "image/svg+xml",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "webp": "image/webp",
        "gif": "image/gif",
        "ico": "image/x-icon",
        "woff2": "font/woff2",
        "woff": "font/woff",
        "ttf": "font/ttf",
        "mp4": "video/mp4",
        "m4v": "video/mp4",
        "mov": "video/quicktime",
        "webm": "video/webm",
        "mp3": "audio/mpeg",
        "m4a": "audio/mp4",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "opus": "audio/ogg",
        "pdf": "application/pdf",
        "txt": "text/plain; charset=utf-8",
        "zip": "application/zip"
    ]

    @discardableResult
    func start() -> UInt16 {
        if port != 0 { return port }
        MightyPaths.ensureFolders()
        for candidate in [UInt16(48217), 48218, 48219, 48220, 48221] {
            guard let nwPort = NWEndpoint.Port(rawValue: candidate) else { continue }
            guard let l = try? NWListener(using: .tcp, on: nwPort) else { continue }
            let sem = DispatchSemaphore(value: 0)
            var ready = false
            l.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ready = true
                    sem.signal()
                case .failed, .cancelled:
                    sem.signal()
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: queue)
            _ = sem.wait(timeout: .now() + 3)
            if ready {
                listener = l
                port = candidate
                return port
            }
            l.cancel()
        }
        return 0
    }

    var baseURL: String {
        "http://127.0.0.1:\(port)"
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(conn, buffer: Data())
    }

    private func receiveRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                conn.cancel()
                return
            }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                self.process(conn, head: head)
                return
            }
            if error != nil || isComplete || buf.count > 65536 {
                conn.cancel()
                return
            }
            self.receiveRequest(conn, buffer: buf)
        }
    }

    private func process(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else {
            conn.cancel()
            return
        }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else {
            conn.cancel()
            return
        }
        let method = String(parts[0])
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        if method != "GET" && method != "HEAD" {
            respond(conn, status: "405 Method Not Allowed", headers: [:], body: Data())
            return
        }
        let isHead = method == "HEAD"
        var path = target
        var query = ""
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            query = String(target[target.index(after: q)...])
        }
        var decodedPath = path.removingPercentEncoding ?? path
        if decodedPath == "/" { decodedPath = "/index.html" }

        var fileURL: URL?
        var mime: String?
        if decodedPath.hasPrefix("/att/") {
            let key = String(decodedPath.dropFirst(5))
            let url = MightyPaths.attachments.appendingPathComponent(MightyPaths.sanitize(key))
            if FileManager.default.fileExists(atPath: url.path) {
                fileURL = url
                mime = queryValue(query, "m")
            }
        } else {
            let rel = String(decodedPath.dropFirst())
            if !rel.contains("..") {
                let url = webRoot.appendingPathComponent(rel)
                if FileManager.default.fileExists(atPath: url.path) {
                    fileURL = url
                    mime = mimeTypes[url.pathExtension.lowercased()]
                }
            }
        }
        guard let url = fileURL else {
            respond(conn, status: "404 Not Found", headers: ["Content-Type": "text/plain"], body: Data("Not found".utf8))
            return
        }
        serveFile(conn, url: url, mime: mime ?? "application/octet-stream", rangeHeader: headers["range"], isHead: isHead)
    }

    private func serveFile(_ conn: NWConnection, url: URL, mime: String, rangeHeader: String?, isHead: Bool) {
        if MightySeal.isSealedFile(url) {
            guard let plain = MightySeal.plainData(at: url) else {
                respond(conn, status: "404 Not Found", headers: [:], body: Data())
                return
            }
            serveData(conn, data: plain, mime: mime, rangeHeader: rangeHeader, isHead: isHead)
            return
        }
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            respond(conn, status: "404 Not Found", headers: [:], body: Data())
            return
        }
        let total = sizeNum.int64Value
        var start: Int64 = 0
        var end: Int64 = total - 1
        var partial = false
        if let rh = rangeHeader, rh.hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let s = Int64(bounds[0]) {
                    start = max(0, min(s, max(0, total - 1)))
                    if let e = Int64(bounds[1]) { end = min(e, total - 1) }
                    partial = true
                } else if let len = Int64(bounds[1]) {
                    start = max(0, total - len)
                    partial = true
                }
            }
        }
        if total <= 0 {
            start = 0
            end = -1
        }
        if end < start { end = start }
        var length: Int64 = total <= 0 ? 0 : (end - start + 1)
        var body = Data()
        if !isHead && length > 0 {
            if let handle = try? FileHandle(forReadingFrom: url) {
                defer { try? handle.close() }
                try? handle.seek(toOffset: UInt64(start))
                body = (try? handle.read(upToCount: Int(length))) ?? Data()
                if Int64(body.count) < length { length = Int64(body.count) }
            }
        }
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        respond(
            conn,
            status: partial ? "206 Partial Content" : "200 OK",
            headers: headers,
            body: body,
            declaredLength: isHead ? length : Int64(body.count)
        )
    }

    private func serveData(_ conn: NWConnection, data: Data, mime: String, rangeHeader: String?, isHead: Bool) {
        let total = data.count
        var start = 0
        var end = total - 1
        var partial = false
        if let rh = rangeHeader, rh.hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if let s = Int(bounds[0]) {
                    start = max(0, min(s, max(0, total - 1)))
                    if let e = Int(bounds[1]) { end = min(e, total - 1) }
                    partial = true
                } else if let len = Int(bounds[1]) {
                    start = max(0, total - len)
                    partial = true
                }
            }
        }
        if total <= 0 {
            start = 0
            end = -1
        }
        if end < start { end = start }
        let length = total <= 0 ? 0 : (end - start + 1)
        var body = Data()
        if !isHead && length > 0 {
            body = data.subdata(in: start..<(start + length))
        }
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache"
        ]
        if partial {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        respond(
            conn,
            status: partial ? "206 Partial Content" : "200 OK",
            headers: headers,
            body: body,
            declaredLength: isHead ? Int64(length) : Int64(body.count)
        )
    }

    private func respond(
        _ conn: NWConnection,
        status: String,
        headers: [String: String],
        body: Data,
        declaredLength: Int64? = nil
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "Content-Length: \(declaredLength ?? Int64(body.count))\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func queryValue(_ query: String, _ name: String) -> String? {
        for pair in query.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2, String(kv[0]) == name {
                return String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return nil
    }
}
