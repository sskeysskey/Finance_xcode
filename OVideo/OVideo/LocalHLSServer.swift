// OVideo/LocalHLSServer.swift
// ⭐ 本机回环 HLS 服务器：把下载目录以 http://127.0.0.1:<port>/<token>/... 暴露给 AVPlayer
//   - 只监听 loopback + 每次启动随机 token，其他进程拿不到内容
//   - 支持 Range / HEAD / keep-alive / 多连接并发（AVPlayer seek 时会并发取分片）
//   - mmap 读文件 + 512KB 分块发送（有背压，不吃内存）
//   - 伪装成图片的 TS 分片：发送时自动剥掉图片头
//   ⚠️ 需要 App Sandbox → Incoming Connections (Server)

import Foundation
import Network

nonisolated final class LocalHLSServer: @unchecked Sendable {
    static let shared = LocalHLSServer()

    /// 每次启动随机的访问令牌
    let token: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    // 以下状态只在 queue 上访问
    private let queue = DispatchQueue(label: "gw.localhls.server", qos: .userInitiated)
    private var listener: NWListener?
    private var readyPort: UInt16?
    private var lastPort: UInt16 = 0
    private var rootPath = ""
    private var failCount = 0
    private var waiters: [UUID: CheckedContinuation<UInt16?, Never>] = [:]
    private var connections: [ObjectIdentifier: LocalHLSConnection] = [:]

    private init() {}

    /// 返回某个本地文件的回环播放地址；服务器起不来返回 nil
    func playbackURL(forFile file: URL, root: URL) async -> URL? {
        let rootStd = root.standardizedFileURL.resolvingSymlinksInPath().path
        let fileStd = file.standardizedFileURL.resolvingSymlinksInPath().path
        guard fileStd.hasPrefix(rootStd + "/") else { return nil }
        let rel = String(fileStd.dropFirst(rootStd.count + 1))
        guard let port = await waitReady(rootPath: rootStd) else { return nil }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))
        let encoded = rel.split(separator: "/")
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(encoded)")
    }

    // MARK: 启动 / 等待就绪
    private func waitReady(rootPath: String) async -> UInt16? {
        await withCheckedContinuation { (c: CheckedContinuation<UInt16?, Never>) in
            queue.async {
                self.rootPath = rootPath
                if let p = self.readyPort, self.listener != nil { c.resume(returning: p); return }
                let id = UUID()
                self.waiters[id] = c
                if self.listener == nil { self.failCount = 0 }
                self.startListenerIfNeeded()
                self.queue.asyncAfter(deadline: .now() + 3) {
                    if let w = self.waiters.removeValue(forKey: id) {
                        print("⚠️ [LocalHLS] 启动超时")
                        w.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func resumeAll(_ port: UInt16?) {
        let ws = waiters; waiters.removeAll()
        for (_, w) in ws { w.resume(returning: port) }
    }

    private func startListenerIfNeeded() {
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = .loopback
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        // 优先复用上次端口：睡眠唤醒后监听器重建，正在播放的 item 地址仍然有效
        let port: NWEndpoint.Port = lastPort == 0 ? .any : (NWEndpoint.Port(rawValue: lastPort) ?? .any)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)

        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            print("❌ [LocalHLS] 创建监听失败: \(error)")
            lastPort = 0
            resumeAll(nil)
            return
        }

        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.listener === l else { return }
            switch state {
            case .ready:
                let p = l.port?.rawValue ?? 0
                self.readyPort = p
                self.lastPort = p
                self.failCount = 0
                print("✅ [LocalHLS] 已就绪 127.0.0.1:\(p)")
                self.resumeAll(p)
            case .failed(let err), .waiting(let err):
                if case .posix(let code) = err, code == .EPERM || code == .EACCES {
                    print("❌ [LocalHLS] 无权限监听端口：请在 Signing & Capabilities → App Sandbox 勾选 Incoming Connections (Server)")
                } else {
                    print("❌ [LocalHLS] 监听异常: \(err)")
                }
                l.cancel()
                self.listener = nil
                self.readyPort = nil
                self.failCount += 1
                if self.failCount <= 3 {
                    if self.failCount >= 2 { self.lastPort = 0 }      // 原端口被占 → 换随机端口
                    self.startListenerIfNeeded()
                } else {
                    self.resumeAll(nil)
                }
            case .cancelled:
                if self.listener === l { self.listener = nil; self.readyPort = nil }
            default:
                break
            }
        }

        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let c = LocalHLSConnection(conn, rootPath: self.rootPath, token: self.token) { [weak self] closed in
                guard let self else { return }
                self.queue.async { self.connections.removeValue(forKey: ObjectIdentifier(closed)) }
            }
            self.connections[ObjectIdentifier(c)] = c
            c.start()
        }

        listener = l
        l.start(queue: queue)
    }
}

// MARK: - 单个 HTTP 连接（支持 keep-alive / 管线化）
nonisolated final class LocalHLSConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let rootPath: String
    private let token: String
    private let queue = DispatchQueue(label: "gw.localhls.conn", qos: .userInitiated)
    private let onClose: (LocalHLSConnection) -> Void
    private var buffer = Data()
    private var closed = false

    private static let chunkSize = 512 * 1024
    private static let maxHeader = 32 * 1024
    private static let headerEnd = Data([13, 10, 13, 10])

    init(_ conn: NWConnection, rootPath: String, token: String,
         onClose: @escaping (LocalHLSConnection) -> Void) {
        self.conn = conn
        self.rootPath = rootPath
        self.token = token
        self.onClose = onClose
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        conn.start(queue: queue)
        receiveMore()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        conn.stateUpdateHandler = nil
        conn.cancel()
        onClose(self)
    }

    private func receiveMore() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty { self.buffer.append(data) }
            if error != nil { self.close(); return }
            if self.handleBufferedRequest() { return }
            if isComplete || self.buffer.count > Self.maxHeader { self.close(); return }
            self.receiveMore()
        }
    }

    /// 缓冲区里有完整请求头 → 处理并返回 true（响应结束后自行决定继续读或关闭）
    private func handleBufferedRequest() -> Bool {
        guard let r = buffer.range(of: Self.headerEnd) else { return false }
        let head = Data(buffer[buffer.startIndex..<r.lowerBound])
        buffer = Data(buffer[r.upperBound...])
        let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) ?? ""
        respond(Request(text))
        return true
    }

    // MARK: 请求解析
    private nonisolated struct Request {
        var method = ""
        var path = ""
        var range: String?
        var keepAlive = true

        init?(_ text: String) {
            let lines = text.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            guard parts.count >= 2 else { return nil }
            method = String(parts[0]).uppercased()
            path = String(parts[1])
            let version = parts.count >= 3 ? String(parts[2]).uppercased() : "HTTP/1.0"
            keepAlive = version != "HTTP/1.0"
            for l in lines.dropFirst() {
                guard let i = l.firstIndex(of: ":") else { continue }
                let k = l[..<i].trimmingCharacters(in: .whitespaces).lowercased()
                let v = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
                if k == "range" { range = v }
                if k == "connection" {
                    let lv = v.lowercased()
                    if lv.contains("close") { keepAlive = false }
                    else if lv.contains("keep-alive") { keepAlive = true }
                }
            }
        }
    }

    // MARK: 响应
    private func respond(_ request: Request?) {
        guard let req = request else { sendSimple(400, "Bad Request", keepAlive: false); return }
        let keepAlive = req.keepAlive
        guard req.method == "GET" || req.method == "HEAD" else {
            sendSimple(405, "Method Not Allowed", keepAlive: false); return
        }
        guard let file = resolve(req.path),
              let data = try? Data(contentsOf: file, options: .alwaysMapped) else {
            sendSimple(404, "Not Found", keepAlive: keepAlive); return
        }

        let ext = file.pathExtension.lowercased()
        let fullRequest = req.range == nil || req.range?.replacingOccurrences(of: " ", with: "") == "bytes=0-"
        let base = (ext == "ts" && fullRequest) ? Self.tsPayloadOffset(data) : 0
        let size = data.count - base

        var start = 0, end = size - 1, status = 200
        if let r = req.range {
            guard let rr = Self.parseRange(r, size: size) else {
                let h = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
                sendHeaderOnly(h, keepAlive: keepAlive)
                return
            }
            (start, end) = rr
            status = 206
        }
        let length = size > 0 ? end - start + 1 : 0

        var h = "HTTP/1.1 \(status) \(status == 206 ? "Partial Content" : "OK")\r\n"
        h += "Content-Type: \(Self.mime(ext))\r\n"
        h += "Content-Length: \(length)\r\n"
        h += "Accept-Ranges: bytes\r\n"
        if status == 206 { h += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        h += ext == "m3u8" ? "Cache-Control: no-cache\r\n" : "Cache-Control: max-age=3600\r\n"
        h += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"

        let isHead = req.method == "HEAD"
        let from = base + start, to = base + start + length
        conn.send(content: Data(h.utf8), completion: .contentProcessed { [weak self] err in
            guard let self, !self.closed else { return }
            if err != nil { self.close(); return }
            if isHead || length == 0 { self.finish(keepAlive: keepAlive); return }
            self.sendBody(data, from: from, to: to, keepAlive: keepAlive)
        })
    }

    private func sendBody(_ data: Data, from: Int, to: Int, keepAlive: Bool) {
        let next = min(to, from + Self.chunkSize)
        let piece = data.subdata(in: from..<next)
        conn.send(content: piece, completion: .contentProcessed { [weak self] err in
            guard let self, !self.closed else { return }
            if err != nil { self.close(); return }       // AVPlayer seek 时会主动断开旧请求，正常
            if next >= to { self.finish(keepAlive: keepAlive) }
            else { self.sendBody(data, from: next, to: to, keepAlive: keepAlive) }
        })
    }

    private func finish(keepAlive: Bool) {
        guard keepAlive else {
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { [weak self] _ in self?.close() })
            return
        }
        if handleBufferedRequest() { return }
        receiveMore()
    }

    private func sendHeaderOnly(_ h: String, keepAlive: Bool) {
        conn.send(content: Data(h.utf8), completion: .contentProcessed { [weak self] err in
            guard let self, !self.closed else { return }
            if err != nil { self.close(); return }
            self.finish(keepAlive: keepAlive)
        })
    }

    private func sendSimple(_ code: Int, _ reason: String, keepAlive: Bool) {
        let body = Data(reason.utf8)
        let h = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var out = Data(h.utf8); out.append(body)
        conn.send(content: out, completion: .contentProcessed { [weak self] err in
            guard let self, !self.closed else { return }
            if err != nil { self.close(); return }
            self.finish(keepAlive: keepAlive)
        })
    }

    // MARK: 路径安全解析（防目录穿越）
    private func resolve(_ rawPath: String) -> URL? {
        var p = rawPath
        if let q = p.firstIndex(where: { $0 == "?" || $0 == "#" }) { p = String(p[..<q]) }
        let comps = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard comps.count >= 2, comps[0] == token else { return nil }
        var u = URL(fileURLWithPath: rootPath, isDirectory: true)
        for c in comps.dropFirst() {
            guard let d = c.removingPercentEncoding, !d.isEmpty, d != ".", d != "..",
                  !d.contains("/"), !d.contains("\0") else { return nil }
            u.appendPathComponent(d)
        }
        let std = u.standardizedFileURL.path
        guard std.hasPrefix(rootPath + "/") else { return nil }
        return URL(fileURLWithPath: std)
    }

    // MARK: 工具
    static func parseRange(_ header: String, size: Int) -> (Int, Int)? {
        guard size > 0 else { return nil }
        let h = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard h.hasPrefix("bytes=") else { return nil }
        let spec = h.dropFirst(6).split(separator: ",").first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let pair = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard pair.count == 2 else { return nil }
        if pair[0].isEmpty {                                    // bytes=-500
            guard let n = Int(pair[1]), n > 0 else { return nil }
            return (max(0, size - n), size - 1)
        }
        guard let s = Int(pair[0]), s >= 0, s < size else { return nil }
        let e = pair[1].isEmpty ? size - 1 : min(Int(pair[1]) ?? (size - 1), size - 1)
        guard e >= s else { return nil }
        return (s, e)
    }

    static func mime(_ ext: String) -> String {
        switch ext {
        case "m3u8":                     return "application/vnd.apple.mpegurl"
        case "ts", "mts", "m2ts":        return "video/mp2t"
        case "mp4", "m4s", "m4v", "cmfv": return "video/mp4"
        case "m4a", "cmfa":              return "audio/mp4"
        case "aac":                      return "audio/aac"
        case "mp3":                      return "audio/mpeg"
        case "ac3":                      return "audio/ac3"
        case "ec3":                      return "audio/eac3"
        case "vtt", "webvtt":            return "text/vtt"
        default:                         return "application/octet-stream"
        }
    }

    /// 伪装成图片的 TS：头部是 PNG/JPG/BMP/GIF → 找到连续 3 个 TS 同步字节的位置
    static func tsPayloadOffset(_ d: Data) -> Int {
        guard d.count > 188 * 3 + 8 else { return 0 }
        return d.withUnsafeBytes { raw -> Int in
            let p = raw.bindMemory(to: UInt8.self)
            if p[0] == 0x47 && p[188] == 0x47 && p[376] == 0x47 { return 0 }   // 正常 TS
            let isPNG = p[0] == 0x89 && p[1] == 0x50 && p[2] == 0x4E && p[3] == 0x47
            let isJPG = p[0] == 0xFF && p[1] == 0xD8 && p[2] == 0xFF
            let isBMP = p[0] == 0x42 && p[1] == 0x4D
            let isGIF = p[0] == 0x47 && p[1] == 0x49 && p[2] == 0x46 && p[3] == 0x38
            guard isPNG || isJPG || isBMP || isGIF else { return 0 }
            let limit = min(d.count - 188 * 3, 2 * 1024 * 1024)
            var i = 1
            while i < limit {
                if p[i] == 0x47 && p[i + 188] == 0x47 && p[i + 376] == 0x47 { return i }
                i += 1
            }
            return 0
        }
    }
}
