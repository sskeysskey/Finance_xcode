// /Users/yanzhang/Coding/Xcode/ONews/ONews/OVideoOfflineSupport.swift
// ⭐ 离线播放支持：AES-128 加密 HLS 的密钥本地化
//   AVAssetDownloadTask 不会保存 AES-128 密钥，断网播放时播放器会去网上拿 key → -1009。
//   做法：下载完成后（或首次联网打开时）取回密钥，内嵌进 movpkg 内 m3u8 的 URI（ovkey://k/<base64url>），
//   播放本地包时由 OfflineHLSKeyLoader 直接返回密钥字节，不再需要网络。

import Foundation
import AVFoundation

enum HLSOfflineKeyFixer {
    static let scheme = "ovkey"

    enum Outcome: Equatable { case notNeeded, fixed, failed }

    // MARK: 属性解析
    private static func attrRegex(_ name: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "[:,]\\s*\(name)=(?:\"([^\"]*)\"|([^,]*))",
                                 options: [.caseInsensitive])
    }
    private static let uriRe = attrRegex("URI")
    private static let methodRe = attrRegex("METHOD")
    private static let keyFormatRe = attrRegex("KEYFORMAT")
    private static let networkURLRe = try? NSRegularExpression(pattern: "NetworkURL=\"([^\"]+)\"",
                                                               options: [.caseInsensitive])

    private static func attr(_ re: NSRegularExpression?, in line: String, quotedOnly: Bool = false) -> String? {
        guard let re = re else { return nil }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let groups = quotedOnly ? [1] : [1, 2]
        for g in groups {
            let r = m.range(at: g)
            if r.location != NSNotFound {
                return ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    /// 若该行是「需要本地化」的 AES 密钥行，返回 URI 原文
    static func fixableURI(line: String) -> String? {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("#EXT-X-KEY:") || t.hasPrefix("#EXT-X-SESSION-KEY:") else { return nil }
        guard let method = attr(methodRe, in: t)?.uppercased(),
              method == "AES-128" || method == "SAMPLE-AES" else { return nil }
        if let kf = attr(keyFormatRe, in: t), kf.lowercased() != "identity" { return nil }   // FairPlay 等不处理
        guard let uri = attr(uriRe, in: t, quotedOnly: true), !uri.isEmpty else { return nil }
        let lower = uri.lowercased()
        if lower.hasPrefix(scheme + ":") || lower.hasPrefix("skd:") || lower.hasPrefix("data:") { return nil }
        return uri
    }

    static func fixableURIs(in text: String) -> [String] {
        var out: [String] = []
        text.enumerateLines { line, _ in
            if let u = fixableURI(line: line) { out.append(u) }
        }
        return out
    }

    // MARK: 编解码
    static func encodeKeyURI(_ key: Data) -> String {
        let b64 = key.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(scheme)://k/\(b64)"
    }

    static func decodeKey(from url: URL) -> Data? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        var s = url.lastPathComponent
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    // MARK: 包内文件
    private static let binaryExts: Set<String> = ["frag", "ts", "mp4", "m4s", "aac", "m4a", "mp3",
                                                  "key", "jpg", "png", "xml", "plist", "bin"]

    static func playlistFiles(in package: URL) -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let en = fm.enumerator(at: package, includingPropertiesForKeys: keys,
                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in en {
            let ext = u.pathExtension.lowercased()
            if binaryExts.contains(ext) { continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                  (v.fileSize ?? 0) < 8 * 1024 * 1024 else { continue }
            if ext == "m3u8" { out.append(u); continue }
            // 无扩展名 / 其它扩展名：看文件头
            if let h = try? FileHandle(forReadingFrom: u) {
                defer { try? h.close() }
                if let d = try? h.read(upToCount: 7), String(data: d, encoding: .utf8) == "#EXTM3U" {
                    out.append(u)
                }
            }
        }
        return out
    }

    /// movpkg 的 xml 里通常记录着原始网络地址，用作相对 URI 的基准
    private static func packageNetworkURLs(in package: URL) -> [URL] {
        let fm = FileManager.default
        guard let en = fm.enumerator(at: package, includingPropertiesForKeys: nil,
                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in en where u.pathExtension.lowercased() == "xml" {
            guard let text = try? String(contentsOf: u, encoding: .utf8), let re = networkURLRe else { continue }
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range(at: 1))
                    .replacingOccurrences(of: "&amp;", with: "&")
                if let url = URL(string: raw), isHTTP(url) { out.append(url) }
            }
        }
        // m3u8 地址优先
        return out.sorted { a, b in
            let am = a.path.lowercased().hasSuffix(".m3u8"), bm = b.path.lowercased().hasSuffix(".m3u8")
            return am && !bm
        }
    }

    private static func isHTTP(_ u: URL) -> Bool {
        let s = u.scheme?.lowercased() ?? ""
        return s == "http" || s == "https"
    }

    private static func absoluteHTTP(_ raw: String) -> URL? {
        guard let u = URL(string: raw), isHTTP(u) else { return nil }
        return u
    }

    // MARK: 网络
    private static func fetchText(_ url: URL) async -> String? {
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func fetchKey(_ url: URL) async -> Data? {
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        for attempt in 0..<2 {
            if let (data, resp) = try? await URLSession.shared.data(for: req) {
                let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? true
                if ok, !data.isEmpty, data.count <= 64 { return data }   // 密钥一般 16 字节；HTML 错误页会被挡掉
            }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
        }
        return nil
    }

    /// 从网络 master / media playlist 中建立「URI 原文 → 绝对地址」映射（处理相对路径 key）
    private static func networkKeyMap(masterURL: URL) async -> (map: [String: URL], bases: [URL]) {
        var map: [String: URL] = [:]
        var bases: [URL] = [masterURL]
        guard let master = await fetchText(masterURL) else { return (map, bases) }

        func collect(_ text: String, base: URL) {
            text.enumerateLines { line, _ in
                if let raw = fixableURI(line: line),
                   let abs = URL(string: raw, relativeTo: base)?.absoluteURL, map[raw] == nil {
                    map[raw] = abs
                }
            }
        }
        collect(master, base: masterURL)

        var variants: [URL] = []
        var expectURI = false
        master.enumerateLines { line, _ in
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasPrefix("#EXT-X-STREAM-INF") { expectURI = true; return }
            if t.hasPrefix("#EXT-X-MEDIA:"), let u = attr(uriRe, in: t, quotedOnly: true),
               let abs = URL(string: u, relativeTo: masterURL)?.absoluteURL {
                variants.append(abs); return
            }
            if expectURI, !t.isEmpty, !t.hasPrefix("#") {
                if let abs = URL(string: t, relativeTo: masterURL)?.absoluteURL { variants.append(abs) }
                expectURI = false
            }
        }
        for v in variants.prefix(6) {
            bases.append(v)
            if let text = await fetchText(v) { collect(text, base: v) }
        }
        return (map, bases)
    }

    // MARK: 主流程（纯后台函数，幂等，可重复调用）
    static func fix(package: URL, masterURL: String) async -> Outcome {
        let files = playlistFiles(in: package)
        var texts: [URL: String] = [:]
        var raws = Set<String>()
        for f in files {
            guard let t = try? String(contentsOf: f, encoding: .utf8) else { continue }
            let r = fixableURIs(in: t)
            if !r.isEmpty { texts[f] = t; raws.formUnion(r) }
        }
        guard !raws.isEmpty else { return .notNeeded }

        var map: [String: URL] = [:]
        var bases = packageNetworkURLs(in: package)
        if raws.contains(where: { absoluteHTTP($0) == nil }),
           let m = URL(string: masterURL), isHTTP(m) {
            let r = await networkKeyMap(masterURL: m)
            map = r.map
            bases += r.bases
        }
        let uniqueMapped = Set(map.values.map(\.absoluteString))

        func resolve(_ raw: String) -> URL? {
            if let u = absoluteHTTP(raw) { return u }
            if let u = map[raw] { return u }
            if uniqueMapped.count == 1, let s = uniqueMapped.first { return URL(string: s) }
            for b in bases {
                if let u = URL(string: raw, relativeTo: b)?.absoluteURL, isHTTP(u) { return u }
            }
            return nil
        }

        var replacement: [String: String] = [:]
        var keyCache: [String: Data] = [:]
        var allOK = true
        for raw in raws.sorted().prefix(300) {
            guard let abs = resolve(raw) else { allOK = false; continue }
            let k = abs.absoluteString
            if keyCache[k] == nil {
                guard let d = await fetchKey(abs) else { allOK = false; break }   // 多半是断网，后面也不用试了
                keyCache[k] = d
            }
            if let d = keyCache[k] { replacement[raw] = encodeKeyURI(d) }
        }
        if raws.count > 300 { allOK = false }
        guard !replacement.isEmpty else {
            print("🔑 [离线密钥] 获取失败（可能未联网），稍后重试: \(package.lastPathComponent)")
            return .failed
        }

        var written = 0
        for (f, t) in texts {
            var lines = t.components(separatedBy: "\n")
            var changed = false
            for i in lines.indices {
                if let raw = fixableURI(line: lines[i]), let new = replacement[raw] {
                    lines[i] = lines[i].replacingOccurrences(of: "URI=\"\(raw)\"", with: "URI=\"\(new)\"")
                    changed = true
                }
            }
            if changed {
                do {
                    try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
                    written += 1
                } catch {
                    allOK = false
                    print("🔑 [离线密钥] 写入失败: \(error)")
                }
            }
        }
        print("🔑 [离线密钥] \(package.lastPathComponent)：\(replacement.count) 个密钥已内嵌，改写 \(written) 个播放列表，完整=\(allOK)")
        return allOK ? .fixed : .failed
    }
}

// MARK: - 本地播放时返回内嵌密钥
final class OfflineHLSKeyLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = OfflineHLSKeyLoader()
    private static let queue = DispatchQueue(label: "ovideo.offlinekey.loader")

    static func attach(to asset: AVURLAsset) {
        asset.resourceLoader.setDelegate(shared, queue: queue)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              url.scheme?.lowercased() == HLSOfflineKeyFixer.scheme,
              let data = HLSOfflineKeyFixer.decodeKey(from: url) else { return false }
        if let info = loadingRequest.contentInformationRequest {
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        loadingRequest.dataRequest?.respond(with: data)
        loadingRequest.finishLoading()
        return true
    }
}
