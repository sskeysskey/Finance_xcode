import Foundation
import SwiftUI
import AppKit
import Combine
import Network

struct DownloadsView: View {
    @ObservedObject var dm = HLSDownloadManager.shared
    @EnvironmentObject var lang: LanguageManager
    @Environment(\.openWindow) private var openWindow
    private let app = AppState.shared
    @State private var pendingDeleteGroup: String?

    private typealias GroupEntry = (key: String, title: String, items: [DownloadItem])

    private var groups: [GroupEntry] {
        let grouped = Dictionary(grouping: dm.items, by: \.groupKey)
        var result: [GroupEntry] = []
        result.reserveCapacity(grouped.count)

        for (k, v) in grouped {
            let title: String
            if let first = v.first, !first.seriesTitle.isEmpty {
                title = first.seriesTitle
            } else {
                title = v.first?.title ?? k
            }
            let sortedItems = v.sorted { a, b in
                a.episodeName.localizedStandardCompare(b.episodeName) == .orderedAscending
            }
            result.append((key: k, title: title, items: sortedItems))
        }

        return result.sorted { a, b in
            a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    var body: some View {
        Group {
            if dm.items.isEmpty {
                ContentUnavailableViewCompat(
                    title: lang.t("还没有下载内容", "No downloads yet"),
                    message: lang.t("下载后即可离线观看，不受网络影响。",
                                    "Downloaded videos play offline anytime."),
                    systemImage: "icloud.and.arrow.down")
            } else {
                List {
                    ForEach(groups, id: \.key) { g in
                        Section {
                            ForEach(g.items) { it in row(it) }
                        } header: {
                            HStack {
                                Text(g.title).font(.headline)
                                Text("\(g.items.count)").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button(lang.t("全部删除", "Delete All")) { pendingDeleteGroup = g.key }
                                    .buttonStyle(.borderless).foregroundStyle(.red)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle(lang.t("下载管理", "Downloads"))
        .navigationSubtitle(lang.t("占用 \(formatBytes(dm.totalDiskUsage))",
                                   "Using \(formatBytes(dm.totalDiskUsage))"))
        .toolbar {
            ToolbarItemGroup {
                Button { dm.resumeAll() } label: { Label(lang.t("全部继续", "Resume All"), systemImage: "play.fill") }
                Button { dm.pauseAll() } label: { Label(lang.t("全部暂停", "Pause All"), systemImage: "pause.fill") }
                Button { NSWorkspace.shared.open(dm.storageRoot) } label: {
                    Label(lang.t("打开文件夹", "Reveal"), systemImage: "folder")
                }
            }
        }
        .alert(lang.t("确认删除该剧全部下载？", "Delete all downloads for this title?"),
               isPresented: Binding(get: { pendingDeleteGroup != nil },
                                    set: { if !$0 { pendingDeleteGroup = nil } })) {
            Button(lang.t("取消", "Cancel"), role: .cancel) { pendingDeleteGroup = nil }
            Button(lang.t("删除", "Delete"), role: .destructive) {
                if let k = pendingDeleteGroup {
                    dm.items.filter { $0.groupKey == k }.forEach { dm.delete($0.id) }
                }
                pendingDeleteGroup = nil
            }
        }
    }

    private func playPayload(for it: DownloadItem) -> PlayPayload {
        let siblings = dm.items
            .filter { $0.groupKey == it.groupKey && $0.state == .completed }
            .sorted { $0.episodeName.localizedStandardCompare($1.episodeName) == .orderedAscending }
        let eps = siblings.enumerated().map {
            EpisodeItem(number: String($0.offset + 1), name: $0.element.episodeName, url: $0.element.episodeKey)
        }
        return PlayPayload(
            seriesTitle: it.seriesTitle, episodeName: it.episodeName, episodeKey: it.episodeKey,
            sourceURL: it.sourceURL, cover: it.cover, channelName: nil,
            episodes: eps.isEmpty
                ? [EpisodeItem(number: "1", name: it.episodeName, url: it.episodeKey)]
                : eps,
            playSource: "downloads")
    }

    private func play(_ it: DownloadItem) {
        openWindow(id: "player", value: playPayload(for: it))
    }

    private func openDetail(_ it: DownloadItem) {
        let title = it.seriesTitle.isEmpty ? it.title : it.seriesTitle
        Task {
            // 没有来源地址（老数据等）时，退化为按片名搜索
            guard let src = it.sourceURL, !src.isEmpty else {
                app.path.append(Route.search(title))
                return
            }
            // 详情接口失败时用本地已有信息兜底
            let item = await VideoAPI.fetchDetail(url: src)
                ?? VideoItem(seriesName: title, sourceURL: src, cover: it.cover)
            app.path.append(Route.detail(item))
        }
    }

    private func row(_ it: DownloadItem) -> some View {
        HStack(spacing: 12) {
            // ⭐ 图片 + 文字：点击 → 详情页
            Button { openDetail(it) } label: {
                HStack(spacing: 12) {
                    CachedImage(url: VideoAPI.coverURL(it.cover))
                        .frame(width: 44, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(it.episodeName.isEmpty ? it.title : it.episodeName)
                            .font(.callout.weight(.medium))
                        if it.state != .completed {
                            ProgressView(value: it.progress).frame(maxWidth: 320)
                        }
                        HStack(spacing: 8) {
                            Text(statusText(it)).font(.caption).foregroundStyle(statusColor(it))
                            if it.state == .downloading, let s = dm.speeds[it.id], s > 0 {
                                Text(formatSpeed(s)).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            if it.bytes > 0 {
                                Text(formatBytes(it.bytes)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()   // ⭐ 空白区域 → 播放（由外层 onTapGesture 处理）

            if it.state == .completed {
                Button { play(it) } label: {
                    Image(systemName: "play.circle.fill").font(.title2)
                }
                .buttonStyle(.borderless)
            } else if it.state == .paused || it.state == .failed {
                Button { dm.resume(it.id) } label: { Image(systemName: "play.fill") }
                    .buttonStyle(.borderless)
            } else {
                Button { dm.pause(it.id) } label: { Image(systemName: "pause.fill") }
                    .buttonStyle(.borderless)
            }

            Button { dm.delete(it.id) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // ⭐ 空白处 → 播放（仅已完成的可以离线播放）
        .onTapGesture {
            if it.state == .completed { play(it) }
        }
        .contextMenu {
            Button(lang.t("在 Finder 中显示", "Show in Finder")) { dm.revealInFinder(it.id) }
            Button(lang.t("删除", "Delete"), role: .destructive) { dm.delete(it.id) }
        }
    }

    private func statusText(_ it: DownloadItem) -> String {
        switch it.state {
        case .queued:      return lang.t("排队中", "Queued")
        case .preparing:   return lang.t("解析中…", "Preparing…")
        case .downloading: return "\(Int(it.progress * 100))% · \(it.done)/\(it.total)"
        case .paused:      return lang.t("已暂停 \(Int(it.progress * 100))%", "Paused \(Int(it.progress * 100))%")
        case .completed:   return lang.t("已完成 · 可离线播放", "Completed · offline ready")
        case .failed:      return lang.t("失败：", "Failed: ") + (it.errorText ?? "")
        }
    }
    private func statusColor(_ it: DownloadItem) -> Color {
        switch it.state {
        case .completed: return .green
        case .failed:    return .red
        case .paused:    return .orange
        case .queued:    return .blue
        default:         return .secondary
        }
    }
}

struct DownloadItem: Codable, Identifiable, Hashable {
    enum State: String, Codable { case queued, preparing, downloading, paused, completed, failed }
    var id: String
    var episodeKey: String       // 原始播放页 URL（解锁/去重判断）
    var mediaURL: String         // 解析后的 m3u8
    var title: String            // "剧名 · 第01集"
    var seriesTitle: String
    var episodeName: String
    var cover: String?
    var sourceURL: String?
    var folder: String
    var total: Int = 0
    var done: Int = 0
    var bytes: Int64 = 0
    var state: State = .queued
    var createdAt: Date = Date()
    var errorText: String?

    var progress: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    var groupKey: String { seriesTitle.isEmpty ? "u:" + id : "s:" + seriesTitle }
}

/// 分片描述（Sendable，可安全跨并发边界传递）
private nonisolated struct HLSSegment: Sendable {
    let url: URL
    let file: String
}

/// 纯网络工具：不属于任何 actor，保证下载不占用主线程
private nonisolated enum HLSNet {
    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 13_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Safari/605.1.15",
                   forHTTPHeaderField: "User-Agent")
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        return r
    }
    static func data(_ url: URL) async throws -> Data {
        let (d, resp) = try await URLSession.shared.data(for: request(url))
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { throw URLError(.badServerResponse) }
        return d
    }
    static func text(_ url: URL) async throws -> String {
        let d = try await data(url)
        return String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self)
    }
}

/// m3u8 文本解析（纯函数，无隔离）
private nonisolated enum M3U8 {
    static func pickVariant(_ text: String, base: URL) -> URL? {
        var best: (Int, URL)?
        let lines = text.components(separatedBy: .newlines)
        for (i, l) in lines.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF") {
            var bw = 0
            if let r = l.range(of: "BANDWIDTH=") {
                let tail = l[r.upperBound...].prefix { $0.isNumber }
                bw = Int(tail) ?? 0
            }
            var j = i + 1
            while j < lines.count,
                  lines[j].trimmingCharacters(in: .whitespaces).isEmpty || lines[j].hasPrefix("#") { j += 1 }
            guard j < lines.count,
                  let u = URL(string: lines[j].trimmingCharacters(in: .whitespaces),
                              relativeTo: base)?.absoluteURL else { continue }
            if best == nil || bw > best!.0 { best = (bw, u) }
        }
        return best?.1
    }
    static func extractURI(_ line: String) -> String? {
        guard let r = line.range(of: "URI=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let e = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<e])
    }
    static func replaceURI(_ line: String, with local: String) -> String {
        guard let uri = extractURI(line) else { return line }
        return line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(local)\"")
    }
}

@MainActor
final class HLSDownloadManager: ObservableObject {
    static let shared = HLSDownloadManager()

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var speeds: [String: Double] = [:]

    private var running: Set<String> = []
    private var runTokens: [String: UUID] = [:]   // 每个 item 当前有效的运行令牌
    private var lastBytes: [String: Int64] = [:]
    private var activity: NSObjectProtocol?
    private var timer: Timer?

    private let maxConcurrentDownloads = 2
    private var maxSegmentConcurrency: Int {
        let v = UserDefaults.standard.integer(forKey: "GW_SegConcurrency")
        return max(2, min(12, v == 0 ? 6 : v))
    }

    // MARK: 路径（nonisolated，后台线程也能安全取）
    nonisolated private var rootDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "GWVideo")
            .appendingPathComponent("Downloads")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    nonisolated private var stateFile: URL { rootDir.appendingPathComponent("state.json") }
    nonisolated func folderURL(_ item: DownloadItem) -> URL { rootDir.appendingPathComponent(item.folder) }
    nonisolated func playlistURL(_ item: DownloadItem) -> URL { folderURL(item).appendingPathComponent("local.m3u8") }
    nonisolated var storageRoot: URL { rootDir }

    private init() {
        load()
        for i in items.indices where items[i].state == .downloading || items[i].state == .preparing {
            items[i].state = .queued
        }
        save()
        // ⭐ 先强绑定 self，再进 Task，避免「捕获的 weak self 在并发代码中被引用」
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        pump()
    }

    // MARK: 查询
    func item(forEpisodeKey key: String) -> DownloadItem? { items.first { $0.episodeKey == key } }
    func isQueuedOrDone(_ key: String) -> Bool { item(forEpisodeKey: key) != nil }

    /// 本地 m3u8 文件路径（仅用于「是否已下载」判断；不要直接交给 AVPlayer）
    func localURL(forEpisodeKey key: String) -> URL? {
        guard let it = item(forEpisodeKey: key), it.state == .completed else { return nil }
        let u = playlistURL(it)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// ⭐ 真正给播放器用的离线地址：
    /// AVFoundation 不支持用 file:// 播放 HLS（m3u8），因此走本机回环 HTTP 服务器。
    /// 服务器起不来（例如未开启 Incoming Connections 权限）时退回 file://。
    func localPlaybackURL(forEpisodeKey key: String) async -> URL? {
        guard let file = localURL(forEpisodeKey: key) else { return nil }
        if let u = await LocalHLSServer.shared.playbackURL(forFile: file, root: storageRoot) {
            return u
        }
        print("⚠️ [LocalHLS] 本地服务器不可用，退回 file:// 播放（可能无法起播）")
        return file
    }

    var completedKeys: Set<String> { Set(items.filter { $0.state == .completed }.map(\.episodeKey)) }
    var totalDiskUsage: Int64 { items.reduce(0) { $0 + $1.bytes } }

    // MARK: 对外操作
    func start(episodeKey: String, mediaURL: String, title: String, seriesTitle: String,
               episodeName: String, cover: String?, sourceURL: String?) {
        if let i = items.firstIndex(where: { $0.episodeKey == episodeKey }) {
            if items[i].state == .paused || items[i].state == .failed {
                items[i].state = .queued; items[i].errorText = nil; save(); pump()
            }
            return
        }
        let it = DownloadItem(id: UUID().uuidString, episodeKey: episodeKey, mediaURL: mediaURL,
                              title: title, seriesTitle: seriesTitle, episodeName: episodeName,
                              cover: cover, sourceURL: sourceURL, folder: UUID().uuidString)
        items.append(it)
        try? FileManager.default.createDirectory(at: folderURL(it), withIntermediateDirectories: true)
        save(); pump()
        let id = AuthManager.shared.trackIdentity
        TrackingManager.shared.track(.downloadStart, userId: id.id, userType: id.type,
                                     videoURL: episodeKey, videoTitle: title)
    }

    func pause(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        runTokens[id] = nil                  // 旧 run 立刻失效
        items[i].state = .paused
        running.remove(id); speeds[id] = 0
        save(); pump()
    }

    func resume(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }),
            items[i].state == .paused || items[i].state == .failed else { return }
        items[i].state = .queued; items[i].errorText = nil
        save(); pump()
    }
    func pauseAll() {
        items.filter { $0.state == .downloading || $0.state == .queued || $0.state == .preparing }
             .forEach { pause($0.id) }
    }
    func resumeAll() { items.filter { $0.state == .paused || $0.state == .failed }.forEach { resume($0.id) } }

    func delete(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        runTokens[id] = nil                  // 旧 run 失效
        running.remove(id)
        try? FileManager.default.removeItem(at: folderURL(items[i]))
        items.remove(at: i)
        speeds[id] = nil; lastBytes[id] = nil
        save(); pump()
    }
    func revealInFinder(_ id: String) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folderURL(it)])
    }

    // MARK: 调度
    private func pump() {
        updateActivity()
        while running.count < maxConcurrentDownloads,
            let next = items.first(where: { $0.state == .queued && !running.contains($0.id) }) {
            let id = next.id
            let token = UUID()
            running.insert(id)
            runTokens[id] = token
            Task { await self.run(id, token: token) }
        }
    }

    private func run(_ id: String, token: UUID) async {
        // run 本身在 MainActor 上，defer 直接同步执行即可
        defer {
            // 只有"仍是当前运行"才清理槽位；过期的旧运行什么都不做
            if runTokens[id] == token {
                runTokens[id] = nil
                running.remove(id)
                speeds[id] = 0
                pump()
            }
        }
        guard let it = items.first(where: { $0.id == id }) else { return }
        setState(id, .preparing)
        do {
            let segs = try await prepare(it)
            if isStale(id, token) { return }
            setState(id, .downloading)
            try await downloadSegments(id: id, token: token, folder: folderURL(it), segments: segs)
            if isStale(id, token) { return }
            setState(id, .completed)
            save()

            // 下载完成 → 仅加入追踪，不视为已追平
            if let src = it.sourceURL {
                SeriesTrackManager.shared.recordWatch(
                    sourceURL: src,
                    title: it.seriesTitle.isEmpty ? it.title : it.seriesTitle,
                    cover: it.cover,
                    episodeName: it.episodeName,
                    channelName: nil,
                    catchUp: false)
            }

            let ident = AuthManager.shared.trackIdentity
            TrackingManager.shared.track(.downloadComplete, userId: ident.id, userType: ident.type,
                                         videoURL: it.episodeKey, videoTitle: it.title)
        } catch is CancellationError {
            // 暂停 / 删除，不需要处理
        } catch {
            if !isStale(id, token), let i = items.firstIndex(where: { $0.id == id }) {
                items[i].state = .failed
                items[i].errorText = error.localizedDescription
                save()
            }
        }
    }

    private func setState(_ id: String, _ s: DownloadItem.State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = s; save()
    }

    private func setCounts(id: String, total: Int, done: Int, bytes: Int64? = nil) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].total = total
        items[i].done = min(done, total)
        if let b = bytes { items[i].bytes = b }
        save()
    }

    /// 当前运行是否已过期（被暂停、删除，或已被新的运行取代）
    private func isStale(_ id: String, _ token: UUID) -> Bool {
        runTokens[id] != token
    }

    private func bump(_ id: String, bytes: Int64) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].done = min(items[i].total, items[i].done + 1)
        items[i].bytes += bytes
    }

    // MARK: 准备：拉 m3u8 → 选码率 → 重写为本地播放列表（nonisolated，不卡 UI）
    nonisolated private func prepare(_ it: DownloadItem) async throws -> [HLSSegment] {
        let dir = folderURL(it)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("segments"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("keys"), withIntermediateDirectories: true)

        // 已准备过 → 直接读缓存清单（断点续传）
        let manifest = dir.appendingPathComponent("segments.json")
        if let d = try? Data(contentsOf: manifest),
           let arr = try? JSONDecoder().decode([[String]].self, from: d), !arr.isEmpty {
            let segs = arr.compactMap { p -> HLSSegment? in
                guard p.count == 2, let u = URL(string: p[0]) else { return nil }
                return HLSSegment(url: u, file: p[1])
            }
            if !segs.isEmpty {
                let scan = Self.scanExisting(dir, segs)
                await setCounts(id: it.id, total: segs.count, done: scan.count, bytes: scan.bytes)
                return segs
            }
        }

        guard var playlistURL = URL(string: it.mediaURL) else { throw URLError(.badURL) }
        var text = try await HLSNet.text(playlistURL)

        // Master playlist → 选最高码率
        if text.contains("#EXT-X-STREAM-INF") {
            guard let variant = M3U8.pickVariant(text, base: playlistURL) else { throw URLError(.cannotParseResponse) }
            playlistURL = variant
            text = try await HLSNet.text(playlistURL)
        }

        var out: [String] = []
        var segs: [HLSSegment] = []
        var urlToFile: [String: String] = [:]
        var keyIdx = 0, mapIdx = 0

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-KEY"), let uri = M3U8.extractURI(line),
                   let abs = URL(string: uri, relativeTo: playlistURL)?.absoluteURL {
                    let name = "keys/key_\(keyIdx).key"; keyIdx += 1
                    let data = try await HLSNet.data(abs)
                    try data.write(to: dir.appendingPathComponent(name))
                    out.append(M3U8.replaceURI(line, with: name))
                } else if line.hasPrefix("#EXT-X-MAP"), let uri = M3U8.extractURI(line),
                          let abs = URL(string: uri, relativeTo: playlistURL)?.absoluteURL {
                    let ext = abs.pathExtension.isEmpty ? "mp4" : abs.pathExtension
                    let name = "segments/init_\(mapIdx).\(ext)"; mapIdx += 1
                    let data = try await HLSNet.data(abs)
                    try data.write(to: dir.appendingPathComponent(name))
                    out.append(M3U8.replaceURI(line, with: name))
                } else if line.hasPrefix("#EXT-X-ENDLIST") {
                    continue
                } else {
                    out.append(line)
                }
                continue
            }
            guard let abs = URL(string: line, relativeTo: playlistURL)?.absoluteURL else { continue }
            if let existing = urlToFile[abs.absoluteString] {
                out.append(existing)
            } else {
                let ext = abs.pathExtension.isEmpty ? "ts" : abs.pathExtension
                let name = String(format: "segments/%05d.%@", segs.count, ext)
                urlToFile[abs.absoluteString] = name
                segs.append(HLSSegment(url: abs, file: name))
                out.append(name)
            }
        }

        guard !segs.isEmpty else { throw URLError(.zeroByteResource) }
        if !out.contains(where: { $0.hasPrefix("#EXT-X-PLAYLIST-TYPE") }) {
            if let i = out.firstIndex(where: { $0.hasPrefix("#EXT-X-TARGETDURATION") }) {
                out.insert("#EXT-X-PLAYLIST-TYPE:VOD", at: i + 1)
            } else { out.insert("#EXT-X-PLAYLIST-TYPE:VOD", at: min(1, out.count)) }
        }
        out.append("#EXT-X-ENDLIST")
        try out.joined(separator: "\n").write(to: dir.appendingPathComponent("local.m3u8"),
                                              atomically: true, encoding: .utf8)
        let dump = segs.map { [$0.url.absoluteString, $0.file] }
        try JSONEncoder().encode(dump).write(to: manifest)

        let scan = Self.scanExisting(dir, segs)
        await setCounts(id: it.id, total: segs.count, done: scan.count, bytes: scan.bytes)
        return segs
    }

    nonisolated private static func scanExisting(_ dir: URL, _ segs: [HLSSegment]) -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        for s in segs {
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(s.file).path)
            let sz = (attrs?[.size] as? Int) ?? 0
            if sz > 0 { count += 1; bytes += Int64(sz) }
        }
        return (count, bytes)
    }

    // MARK: 分片并发下载（滑动窗口）
    private func downloadSegments(id: String, token: UUID, folder: URL, segments: [HLSSegment]) async throws {
        let limit = maxSegmentConcurrency
        var next = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            while next < segments.count, next < limit {
                let seg = segments[next]; next += 1
                group.addTask { try await self.processSegment(id: id, token: token, folder: folder, seg: seg) }
            }
            while try await group.next() != nil {
                if isStale(id, token) { group.cancelAll(); throw CancellationError() }
                if next < segments.count {
                    let seg = segments[next]; next += 1
                    group.addTask { try await self.processSegment(id: id, token: token, folder: folder, seg: seg) }
                }
            }
        }
    }

    nonisolated private func processSegment(id: String, token: UUID, folder: URL, seg: HLSSegment) async throws {
        if await isStale(id, token) { throw CancellationError() }
        let fm = FileManager.default
        let dest = folder.appendingPathComponent(seg.file)
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           let sz = attrs[.size] as? Int, sz > 0 {
            return                                    // 已存在
        }
        var lastErr: Error?
        for attempt in 0..<3 {
            if await isStale(id, token) { throw CancellationError() }
            do {
                let data = try await HLSNet.data(seg.url)
                if await isStale(id, token) { throw CancellationError() }   // 下载完再检查一次，避免旧运行写入
                try data.write(to: dest, options: .atomic)
                await bump(id, bytes: Int64(data.count))
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = error
                try? await Task.sleep(nanoseconds: UInt64(400_000_000 * (attempt + 1)))
            }
        }
        throw lastErr ?? URLError(.unknown)
    }

    // MARK: 每秒 tick：测速 + 持久化
    private func tick() {
        for it in items where it.state == .downloading {
            let prev = lastBytes[it.id] ?? it.bytes
            speeds[it.id] = Double(max(0, it.bytes - prev))
            lastBytes[it.id] = it.bytes
        }
        if items.contains(where: { $0.state == .downloading }) { save(throttled: true) }
        updateActivity()
    }

    /// 下载时禁止 App Nap 与系统休眠
    private func updateActivity() {
        let busy = items.contains { $0.state == .downloading || $0.state == .preparing }
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading video")
        } else if !busy, let a = activity {
            ProcessInfo.processInfo.endActivity(a); activity = nil
        }
    }

    // MARK: 持久化
    private var lastSave = Date.distantPast
    private func save(throttled: Bool = false) {
        if throttled, Date().timeIntervalSince(lastSave) < 2 { return }
        lastSave = Date()
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: stateFile, options: .atomic) }
    }
    private func load() {
        guard let d = try? Data(contentsOf: stateFile),
              let a = try? JSONDecoder().decode([DownloadItem].self, from: d) else { return }
        items = a
    }
}

// MARK: - ⭐ 本机回环 HLS 服务器
/// Apple 明确不支持 AVPlayer 直接以 file:// 播放 m3u8（会一直卡在加载）。
/// 这里用 Network.framework 在 127.0.0.1 随机端口起一个极简 HTTP/1.1 静态文件服务器，
/// 只暴露下载目录，路径带随机令牌，防目录穿越，支持 Range / HEAD / keep-alive。
/// 需要在 App Sandbox 里勾选「Incoming Connections (Server)」。
nonisolated final class LocalHLSServer: @unchecked Sendable {
    static let shared = LocalHLSServer()

    private let queue = DispatchQueue(label: "com.ovideo.local-hls-server", qos: .userInitiated)
    private let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    // 以下状态只在 queue 上读写
    private var listener: NWListener?
    private var isReady = false
    private var port: UInt16 = 0
    private var rootURL: URL?
    private var startSerial = 0
    private var waiters: [CheckedContinuation<UInt16?, Never>] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    private static let headerEnd = Data([13, 10, 13, 10])     // \r\n\r\n
    private static let maxHeaderBytes = 32 * 1024
    private static let chunkSize = 256 * 1024

    private init() {}

    /// 把下载目录下的文件映射为 http://127.0.0.1:port/token/相对路径
    func playbackURL(forFile file: URL, root: URL) async -> URL? {
        let rootStd = root.standardizedFileURL
        let rootPath = Self.dirPath(rootStd)
        let filePath = file.standardizedFileURL.path
        guard filePath.hasPrefix(rootPath) else { return nil }
        let rel = String(filePath.dropFirst(rootPath.count))
        guard !rel.isEmpty, let port = await ensureRunning(root: rootStd) else { return nil }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#;")
        let encoded = rel.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0)
        }.joined(separator: "/")
        return URL(string: "http://127.0.0.1:\(port)/\(token)/\(encoded)")
    }

    private static func dirPath(_ u: URL) -> String {
        let p = u.path
        return p.hasSuffix("/") ? p : p + "/"
    }

    // MARK: 启动
    private func ensureRunning(root: URL) async -> UInt16? {
        await withCheckedContinuation { (cont: CheckedContinuation<UInt16?, Never>) in
            queue.async {
                self.rootURL = root
                if self.isReady, self.port != 0 {
                    cont.resume(returning: self.port)
                    return
                }
                self.waiters.append(cont)
                if self.listener == nil { self.startListener() }
            }
        }
    }

    private func startListener() {
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            print("❌ [LocalHLS] 无法创建监听：\(error)（请确认 App Sandbox 已勾选 Incoming Connections (Server)）")
            finishWaiters(nil)
            return
        }
        listener = l
        l.stateUpdateHandler = { [weak self] state in self?.listenerStateChanged(state) }
        l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        l.start(queue: queue)

        // 启动超时保护：避免播放器永远等端口
        startSerial += 1
        let serial = startSerial
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, serial == self.startSerial, !self.isReady, self.listener != nil else { return }
            print("❌ [LocalHLS] 启动超时")
            self.resetListener()
            self.finishWaiters(nil)
        }
    }

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            isReady = true
            port = listener?.port?.rawValue ?? 0
            print("✅ [LocalHLS] 127.0.0.1:\(port)")
            finishWaiters(port == 0 ? nil : port)
        case .failed(let e):
            print("❌ [LocalHLS] 监听失败：\(e)")
            resetListener()
            finishWaiters(nil)
        case .waiting(let e):
            print("⚠️ [LocalHLS] 等待中：\(e)")
        default:
            break
        }
    }

    private func resetListener() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        isReady = false
        port = 0
    }

    private func finishWaiters(_ p: UInt16?) {
        let ws = waiters
        waiters.removeAll()
        ws.forEach { $0.resume(returning: p) }
    }

    // MARK: 连接
    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed:
                self.connections[id]?.cancel()
                self.connections[id] = nil
            case .cancelled:
                self.connections[id] = nil
            default:
                break
            }
        }
        conn.start(queue: queue)
        process(conn, buffer: Data())
    }

    /// 先看缓冲里有没有完整请求头，没有再继续收
    private func process(_ conn: NWConnection, buffer: Data) {
        if let r = buffer.range(of: Self.headerEnd) {
            let head = Data(buffer[buffer.startIndex..<r.lowerBound])
            let rest = Data(buffer[r.upperBound...])
            handle(conn, head: head) { [weak self] keepAlive in
                if keepAlive, let self { self.process(conn, buffer: rest) } else { conn.cancel() }
            }
            return
        }
        if buffer.count > Self.maxHeaderBytes { conn.cancel(); return }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data, !data.isEmpty {
                buf.append(data)
            } else if error != nil || isComplete {
                conn.cancel(); return
            }
            self.process(conn, buffer: buf)
        }
    }

    private func handle(_ conn: NWConnection, head: Data, next: @escaping @Sendable (Bool) -> Void) {
        let text = String(decoding: head, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.isEmpty ? "" : lines.removeFirst()
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 3 else {
            return respond(conn, 400, "Bad Request", keepAlive: false, next)
        }
        let method = parts[0].uppercased()
        var headers: [String: String] = [:]
        for line in lines {
            guard let i = line.firstIndex(of: ":") else { continue }
            let k = line[..<i].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        let keepAlive = parts[2].uppercased() == "HTTP/1.1"
            && headers["connection"]?.lowercased() != "close"

        guard method == "GET" || method == "HEAD" else {
            return respond(conn, 405, "Method Not Allowed", keepAlive: false, next)
        }
        guard let file = resolveFile(String(parts[1])) else {
            return respond(conn, 404, "Not Found", keepAlive: keepAlive, next)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0

        var start: UInt64 = 0
        var length = size
        var status = "200 OK"
        var extra = ""
        if let rh = headers["range"] {
            guard let r = Self.parseRange(rh, size: size) else {
                let h = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\n"
                      + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(h.utf8), completion: .contentProcessed { _ in next(false) })
                return
            }
            start = r.start
            length = r.end - r.start + 1
            status = "206 Partial Content"
            extra = "Content-Range: bytes \(r.start)-\(r.end)/\(size)\r\n"
        }

        var fileHandle: FileHandle?
        if method == "GET", length > 0 {
            guard let h = try? FileHandle(forReadingFrom: file) else {
                return respond(conn, 500, "Internal Server Error", keepAlive: false, next)
            }
            do { try h.seek(toOffset: start) } catch {
                try? h.close()
                return respond(conn, 500, "Internal Server Error", keepAlive: false, next)
            }
            fileHandle = h
        }

        let header = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(Self.mime(for: file))\r\n"
            + "Content-Length: \(length)\r\n"
            + "Accept-Ranges: bytes\r\n"
            + "Cache-Control: no-store\r\n"
            + extra
            + "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"

        let fh = fileHandle
        let total = length
        conn.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] err in
            guard err == nil, let self else { try? fh?.close(); next(false); return }
            guard let fh else { next(keepAlive); return }
            self.stream(conn, fh, remaining: total) { ok in next(ok && keepAlive) }
        })
    }

    /// 分块发送文件，避免大文件整块读进内存
    private func stream(_ conn: NWConnection, _ fh: FileHandle, remaining: UInt64,
                        done: @escaping @Sendable (Bool) -> Void) {
        if remaining == 0 { try? fh.close(); done(true); return }
        let n = Int(min(remaining, UInt64(Self.chunkSize)))
        let chunk: Data
        do { chunk = try fh.read(upToCount: n) ?? Data() } catch {
            try? fh.close(); done(false); return
        }
        if chunk.isEmpty { try? fh.close(); done(false); return }
        let left = remaining - UInt64(chunk.count)
        conn.send(content: chunk, completion: .contentProcessed { [weak self] err in
            guard err == nil, let self else { try? fh.close(); done(false); return }
            self.stream(conn, fh, remaining: left, done: done)
        })
    }

    private func respond(_ conn: NWConnection, _ code: Int, _ reason: String, keepAlive: Bool,
                         _ next: @escaping @Sendable (Bool) -> Void) {
        let h = "HTTP/1.1 \(code) \(reason)\r\nContent-Length: 0\r\n"
              + "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        conn.send(content: Data(h.utf8), completion: .contentProcessed { err in
            next(err == nil && keepAlive)
        })
    }

    // MARK: 工具
    /// 路径 → 本地文件（校验令牌、禁止 .. 穿越、只允许下载目录内的普通文件）
    private func resolveFile(_ target: String) -> URL? {
        guard let root = rootURL else { return nil }
        var path = Substring(target)
        if let q = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<q] }
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count >= 2, comps[0] == token else { return nil }

        var url = root
        for raw in comps.dropFirst() {
            guard let c = raw.removingPercentEncoding, !c.isEmpty, c != ".", c != "..",
                  !c.contains("/"), !c.contains("\u{0}") else { return nil }
            url.appendPathComponent(c, isDirectory: false)
        }
        guard url.standardizedFileURL.path.hasPrefix(Self.dirPath(root)) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
              !isDir.boolValue else { return nil }
        return url
    }

    /// 解析 Range：返回 nil 表示无法满足（416）；无法识别的写法按整文件处理
    private static func parseRange(_ header: String, size: UInt64) -> (start: UInt64, end: UInt64)? {
        guard size > 0 else { return nil }
        let full = (start: UInt64(0), end: size - 1)
        guard header.lowercased().hasPrefix("bytes=") else { return full }
        let spec = header.dropFirst(6).split(separator: ",").first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let ab = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard ab.count == 2 else { return full }

        if ab[0].isEmpty {                                   // bytes=-N（末尾 N 字节）
            guard let n = UInt64(ab[1]), n > 0 else { return nil }
            let len = min(n, size)
            return (size - len, size - 1)
        }
        guard let s = UInt64(ab[0]), s < size else { return nil }
        var e = size - 1
        if !ab[1].isEmpty {
            guard let x = UInt64(ab[1]), x >= s else { return nil }
            e = min(x, size - 1)
        }
        return (s, e)
    }

    private static func mime(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m3u8", "m3u":               return "application/vnd.apple.mpegurl"
        case "ts", "mts", "m2ts":         return "video/mp2t"
        case "mp4", "m4s", "m4v", "cmfv": return "video/mp4"
        case "m4a", "cmfa":               return "audio/mp4"
        case "aac":                       return "audio/aac"
        case "mp3":                       return "audio/mpeg"
        case "vtt", "webvtt":             return "text/vtt"
        case "key", "bin":                return "application/octet-stream"
        default:
            // 有的源把 ts 分片伪装成 .jpg/.png/.html 等扩展名，按 ts 返回
            return url.path.contains("/segments/") ? "video/mp2t" : "application/octet-stream"
        }
    }
}