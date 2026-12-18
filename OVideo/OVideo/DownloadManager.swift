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
            guard let src = it.sourceURL, !src.isEmpty else {
                app.path.append(Route.search(title))
                return
            }
            let item = await VideoAPI.fetchDetail(url: src)
                ?? VideoItem(seriesName: title, sourceURL: src, cover: it.cover)
            app.path.append(Route.detail(item))
        }
    }

    private func row(_ it: DownloadItem) -> some View {
        HStack(spacing: 12) {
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

            Spacer()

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
    var episodeKey: String
    var mediaURL: String
    var title: String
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
    /// ⭐ 已通过离线校验（播放列表里不再有网络地址 + 文件齐全）
    var offlineReady: Bool?

    var progress: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    var groupKey: String { seriesTitle.isEmpty ? "u:" + id : "s:" + seriesTitle }
}

private nonisolated struct HLSSegment: Sendable {
    let url: URL
    let file: String
}

/// 只触发一次的闸门（用于「最多等 N 秒」）
private nonisolated final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func fire(_ c: CheckedContinuation<Void, Never>) {
        lock.lock(); let first = !done; done = true; lock.unlock()
        if first { c.resume() }
    }
}

/// 纯网络工具（独立会话：不写 URLCache，避免分片把磁盘缓存撑爆）
private nonisolated enum HLSNet {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 600
        c.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: c)
    }()

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        r.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 13_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Safari/605.1.15",
                   forHTTPHeaderField: "User-Agent")
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        return r
    }
    static func fetch(_ url: URL) async throws -> (Data, URL) {
        let (d, resp) = try await session.data(for: request(url))
        if let h = resp as? HTTPURLResponse, h.statusCode >= 400 { throw URLError(.badServerResponse) }
        return (d, resp.url ?? url)
    }
    static func data(_ url: URL) async throws -> Data { try await fetch(url).0 }
    static func text(_ url: URL) async throws -> (String, URL) {
        let (d, final) = try await fetch(url)
        return (String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self), final)
    }
}

private nonisolated enum M3U8 {
    static let segmentExts: Set<String> = ["ts", "mts", "m2ts", "mp4", "m4s", "m4v", "cmfv",
                                           "m4a", "cmfa", "aac", "mp3", "ac3", "ec3", "vtt", "webvtt"]

    /// 读取标签属性：[:,]NAME=value 或 NAME="value"（不会误匹配 AVERAGE-BANDWIDTH）
    static func attr(_ line: String, _ name: String) -> String? {
        for sep in [":", ","] {
            guard let r = line.range(of: sep + name + "=") else { continue }
            let rest = line[r.upperBound...]
            if rest.hasPrefix("\"") {
                let body = rest.dropFirst()
                guard let e = body.firstIndex(of: "\"") else { return nil }
                return String(body[..<e])
            }
            return String(rest.prefix { $0 != "," }).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// ⭐ 选码率：优先「音视频合流」的变体（独立音轨不会被下载，会导致没声音），其次带宽最高
    static func pickVariant(_ text: String, base: URL) -> URL? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var externalAudio = Set<String>()
        for l in lines where l.hasPrefix("#EXT-X-MEDIA:") {
            if attr(l, "TYPE")?.uppercased() == "AUDIO",
               let uri = attr(l, "URI"), !uri.isEmpty,
               let g = attr(l, "GROUP-ID") {
                externalAudio.insert(g)
            }
        }
        var best: (muxed: Bool, bw: Int, url: URL)?
        for (i, l) in lines.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF") {
            let bw = Int(attr(l, "BANDWIDTH") ?? "") ?? 0
            let muxed = attr(l, "AUDIO").map { !externalAudio.contains($0) } ?? true
            var j = i + 1
            while j < lines.count, lines[j].isEmpty || lines[j].hasPrefix("#") { j += 1 }
            guard j < lines.count,
                  let u = URL(string: lines[j], relativeTo: base)?.absoluteURL else { continue }
            if let b = best {
                if (muxed && !b.muxed) || (muxed == b.muxed && bw > b.bw) { best = (muxed, bw, u) }
            } else {
                best = (muxed, bw, u)
            }
        }
        if let b = best, !b.muxed {
            print("⚠️ [下载] 该片源音轨独立，当前只下载视频轨，离线可能无声")
        }
        return best?.url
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
    static func segmentExt(_ u: URL, fmp4: Bool) -> String {
        let e = u.pathExtension.lowercased()
        return segmentExts.contains(e) ? e : (fmp4 ? "m4s" : "ts")
    }
    static func initExt(_ u: URL) -> String {
        let e = u.pathExtension.lowercased()
        return ["mp4", "m4s", "m4v", "cmfv", "m4a", "cmfa"].contains(e) ? e : "mp4"
    }
    static func isRemote(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.hasPrefix("http://") || l.hasPrefix("https://")
    }
}

@MainActor
final class HLSDownloadManager: ObservableObject {
    static let shared = HLSDownloadManager()

    @Published private(set) var items: [DownloadItem] = []
    @Published private(set) var speeds: [String: Double] = [:]

    private var running: Set<String> = []
    private var runTokens: [String: UUID] = [:]
    private var lastBytes: [String: Int64] = [:]
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var offlineChecks: [String: Task<Bool, Never>] = [:]
    /// ⭐ 分片完成计数先攒在这里，每秒合并一次再发布（原来每个分片都触发整页重绘）
    private var pendingDone: [String: Int] = [:]
    private var pendingBytes: [String: Int64] = [:]

    private let maxConcurrentDownloads = 2
    private var maxSegmentConcurrency: Int {
        let v = UserDefaults.standard.integer(forKey: "GW_SegConcurrency")
        return max(2, min(12, v == 0 ? 6 : v))
    }

    // MARK: 路径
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
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        pump()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.prepareAllOfflineIfNeeded()
        }
    }

    // MARK: 查询
    func item(forEpisodeKey key: String) -> DownloadItem? { items.first { $0.episodeKey == key } }
    func isQueuedOrDone(_ key: String) -> Bool { item(forEpisodeKey: key) != nil }

    func localURL(forEpisodeKey key: String) -> URL? {
        guard let it = item(forEpisodeKey: key), it.state == .completed else { return nil }
        let u = playlistURL(it)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// ⭐ 给播放器用的离线地址（本机回环服务器）
    ///   ① 起播前快速校验文件齐全；不齐全 → 标记失败（可「继续」补全）并返回 nil（调用方走在线）
    ///   ② 离线准备最多等 8s，网络差也不会长时间卡在"正在加载"，没做完的后台继续
    func localPlaybackURL(forEpisodeKey key: String) async -> URL? {
        guard let it = item(forEpisodeKey: key), it.state == .completed else { return nil }
        let dir = folderURL(it)
        let file = playlistURL(it)
        let root = storageRoot
        let id = it.id
        let missing = await Task.detached(priority: .userInitiated) {
            HLSDownloadManager.missingFileCount(dir)
        }.value
        if missing != 0 {
            markIncomplete(id, missing: missing)
            return nil
        }
        if it.offlineReady != true {
            let t = Task { await self.ensureOfflineReady(id) }
            await Self.waitAtMost(seconds: 8, t)
        }
        if let u = await LocalHLSServer.shared.playbackURL(forFile: file, root: root) {
            return u
        }
        print("⚠️ [LocalHLS] 本地服务器不可用，退回 file:// 播放（可能无法起播，请检查沙盒 Incoming Connections）")
        return file
    }

    nonisolated private static func waitAtMost(seconds: Double, _ task: Task<Bool, Never>) async {
        let gate = OnceGate()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            Task { _ = await task.value; gate.fire(c) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                gate.fire(c)
            }
        }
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
        flushProgress()
        runTokens[id] = nil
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
        runTokens[id] = nil
        running.remove(id)
        pendingDone[id] = nil; pendingBytes[id] = nil
        try? FileManager.default.removeItem(at: folderURL(items[i]))
        items.remove(at: i)
        speeds[id] = nil; lastBytes[id] = nil
        save(); pump()
    }
    func revealInFinder(_ id: String) {
        guard let it = items.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folderURL(it)])
    }

    // MARK: 离线校验
    private func markIncomplete(_ id: String, missing: Int) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = .failed
        items[i].offlineReady = nil
        items[i].errorText = missing < 0
            ? T("本地播放列表丢失，点 ▶ 重新补全", "Local playlist missing, tap ▶ to repair")
            : T("本地缺少 \(missing) 个文件，点 ▶ 补全", "\(missing) local files missing, tap ▶ to repair")
        save()
        print("⚠️ [离线校验] \(items[i].title) 文件不完整（\(missing)）")
    }

    @discardableResult
    func ensureOfflineReady(_ id: String) async -> Bool {
        if let t = offlineChecks[id] { return await t.value }
        guard let it = items.first(where: { $0.id == id }), it.state == .completed else { return false }
        if it.offlineReady == true { return true }
        let dir = folderURL(it)
        let t = Task.detached(priority: .utility) { await HLSDownloadManager.localizeRemoteRefs(dir) }
        offlineChecks[id] = t
        let ok = await t.value
        offlineChecks[id] = nil
        if ok, let i = items.firstIndex(where: { $0.id == id }), items[i].offlineReady != true {
            items[i].offlineReady = true
            save()
        }
        return ok
    }

    func prepareAllOfflineIfNeeded() {
        let pending = items.filter { $0.state == .completed && $0.offlineReady != true }.map(\.id)
        guard !pending.isEmpty else { return }
        Task { @MainActor in
            for id in pending { await self.ensureOfflineReady(id) }
        }
    }

    /// 统计本地播放列表引用的、磁盘上缺失 / 为空的文件数；-1 = 播放列表本身不存在
    /// - Parameter auxOnly: 只检查 # 标签里的引用（密钥 / init 段），不查分片
    nonisolated static func missingFileCount(_ dir: URL, auxOnly: Bool = false) -> Int {
        let list = dir.appendingPathComponent("local.m3u8")
        guard let text = try? String(contentsOf: list, encoding: .utf8) else { return -1 }
        let fm = FileManager.default
        var checked = Set<String>()
        var missing = 0
        func check(_ rel: String) {
            guard !rel.isEmpty, checked.insert(rel).inserted else { return }
            if let u = URL(string: rel), let s = u.scheme, !s.isEmpty { return }   // 网络 / data 地址交给离线校验
            let p = dir.appendingPathComponent(rel).path
            let sz = ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0
            if sz <= 0 { missing += 1 }
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if let u = M3U8.extractURI(line) { check(u) }
            } else if !auxOnly {
                check(line)
            }
        }
        return missing
    }

    /// ⭐ 播放列表里残留的网络地址（密钥 / init 段 / 字幕等）下载到本地并改写，补 ENDLIST。
    ///   幂等；返回 true = 已完全不依赖网络
    nonisolated static func localizeRemoteRefs(_ dir: URL) async -> Bool {
        let file = dir.appendingPathComponent("local.m3u8")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return false }
        var lines = text.components(separatedBy: "\n")
        var changed = false
        var allOK = true
        var cache: [String: String] = [:]
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("keys"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("segments"), withIntermediateDirectories: true)

        for i in lines.indices {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                guard let uri = M3U8.extractURI(line), M3U8.isRemote(uri), let u = URL(string: uri) else { continue }
                if let name = cache[uri] {
                    lines[i] = M3U8.replaceURI(line, with: name); changed = true; continue
                }
                let isKey = line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-SESSION-KEY")
                let tag = String(UUID().uuidString.prefix(8)).lowercased()
                let name = isKey ? "keys/fix_\(tag).key"
                                 : "segments/fix_\(tag).\(u.pathExtension.isEmpty ? "bin" : u.pathExtension)"
                guard let d = try? await HLSNet.data(u), !d.isEmpty,
                      (try? d.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil else {
                    allOK = false; continue
                }
                cache[uri] = name
                lines[i] = M3U8.replaceURI(line, with: name)
                changed = true
            } else if M3U8.isRemote(line) {
                allOK = false
            }
        }
        if !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#EXT-X-ENDLIST") }) {
            while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.removeLast() }
            lines.append("#EXT-X-ENDLIST")
            changed = true
        }
        if changed {
            do { try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8) }
            catch { allOK = false }
        }
        return allOK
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
        defer {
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
            let dir = folderURL(it)
            try await downloadSegments(id: id, token: token, folder: dir, segments: segs)
            if isStale(id, token) { return }

            let missing = await Task.detached(priority: .utility) {
                HLSDownloadManager.missingFileCount(dir)
            }.value
            if isStale(id, token) { return }
            if missing != 0 {
                throw NSError(domain: "GW", code: -2, userInfo: [NSLocalizedDescriptionKey:
                    T("仍有 \(max(missing, 1)) 个文件未下载成功，点 ▶ 重试",
                      "\(max(missing, 1)) files failed, tap ▶ to retry")])
            }
            let ready = await HLSDownloadManager.localizeRemoteRefs(dir)
            if isStale(id, token) { return }
            if let i = items.firstIndex(where: { $0.id == id }) { items[i].offlineReady = ready }
            setState(id, .completed)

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
        } catch {
            if !isStale(id, token), let i = items.firstIndex(where: { $0.id == id }) {
                flushProgress()
                items[i].state = .failed
                items[i].errorText = error.localizedDescription
                save()
            }
        }
    }

    private func setState(_ id: String, _ s: DownloadItem.State) {
        flushProgress()
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = s; save()
    }

    private func setCounts(id: String, total: Int, done: Int, bytes: Int64? = nil) {
        pendingDone[id] = nil; pendingBytes[id] = nil
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].total = total
        items[i].done = min(done, total)
        if let b = bytes { items[i].bytes = b }
        save()
    }

    private func updateMediaURL(_ id: String, _ url: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].mediaURL = url
        save()
    }

    private func isStale(_ id: String, _ token: UUID) -> Bool { runTokens[id] != token }

    private func bump(_ id: String, bytes: Int64) {
        pendingDone[id, default: 0] += 1
        pendingBytes[id, default: 0] += bytes
    }

    /// 把攒下的分片进度一次性写入 items（只发布一次）
    private func flushProgress() {
        guard !pendingDone.isEmpty || !pendingBytes.isEmpty else { return }
        var arr = items
        for (id, n) in pendingDone {
            guard let i = arr.firstIndex(where: { $0.id == id }) else { continue }
            arr[i].done = min(arr[i].total, arr[i].done + n)
            arr[i].bytes += pendingBytes[id] ?? 0
        }
        pendingDone.removeAll(); pendingBytes.removeAll()
        items = arr
    }

    // MARK: 准备：拉 m3u8 → 选码率 → 本地化密钥/init → 重写本地播放列表
    nonisolated private func prepare(_ it: DownloadItem) async throws -> [HLSSegment] {
        let dir = folderURL(it)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("segments"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: dir.appendingPathComponent("keys"), withIntermediateDirectories: true)

        let manifest = dir.appendingPathComponent("segments.json")
        let localList = dir.appendingPathComponent("local.m3u8")

        // ⭐ 断点续传：清单 + 本地播放列表都在，且密钥 / init 段齐全，才直接续传
        var oldCount = 0
        if let d = try? Data(contentsOf: manifest),
           let arr = try? JSONDecoder().decode([[String]].self, from: d), !arr.isEmpty {
            let segs = arr.compactMap { p -> HLSSegment? in
                guard p.count == 2, let u = URL(string: p[0]) else { return nil }
                return HLSSegment(url: u, file: p[1])
            }
            oldCount = segs.count
            if !segs.isEmpty, fm.fileExists(atPath: localList.path),
               Self.missingFileCount(dir, auxOnly: true) == 0 {
                let scan = Self.scanExisting(dir, segs)
                await setCounts(id: it.id, total: segs.count, done: scan.count, bytes: scan.bytes)
                return segs
            }
            print("♻️ [下载] 本地播放列表或密钥缺失，重建播放列表: \(it.title)")
        }

        guard let startURL = URL(string: it.mediaURL) else { throw URLError(.badURL) }
        var text: String
        var base: URL
        do {
            (text, base) = try await HLSNet.text(startURL)
        } catch {
            if error is CancellationError { throw error }
            // ⭐ 解析地址可能已过期（带时效 token）→ 用剧集地址重新解析一次
            guard let fresh = try? await VideoAPI.resolveRealURL(episodeURL: it.episodeKey),
                  fresh != it.mediaURL, let u = URL(string: fresh) else { throw error }
            print("🔁 [下载] 原地址失效，已重新解析: \(it.title)")
            (text, base) = try await HLSNet.text(u)
            await updateMediaURL(it.id, fresh)
        }

        var hops = 0
        while text.contains("#EXT-X-STREAM-INF") {
            hops += 1
            guard hops <= 3, let variant = M3U8.pickVariant(text, base: base) else {
                throw URLError(.cannotParseResponse)
            }
            (text, base) = try await HLSNet.text(variant)
        }
        guard text.contains("#EXTINF") else { throw URLError(.cannotParseResponse) }
        let fmp4 = text.contains("#EXT-X-MAP")

        var out: [String] = []
        var segs: [HLSSegment] = []
        var urlToFile: [String: String] = [:]
        var keyFiles: [String: String] = [:]
        var mapFiles: [String: String] = [:]

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                if line.hasPrefix("#EXT-X-ENDLIST") { continue }
                if line.hasPrefix("#EXT-X-PLAYLIST-TYPE") { out.append("#EXT-X-PLAYLIST-TYPE:VOD"); continue }
                let isKey = line.hasPrefix("#EXT-X-KEY")
                let isMap = line.hasPrefix("#EXT-X-MAP")
                guard isKey || isMap, let uri = M3U8.extractURI(line) else { out.append(line); continue }
                let lower = uri.lowercased()
                if lower.hasPrefix("data:") { out.append(line); continue }
                if lower.hasPrefix("skd:") {
                    throw NSError(domain: "GW", code: -3, userInfo: [NSLocalizedDescriptionKey:
                        "该视频使用 FairPlay 加密，无法离线下载 / FairPlay protected"])
                }
                guard let abs = URL(string: uri, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
                let k = abs.absoluteString
                if let name = isKey ? keyFiles[k] : mapFiles[k] {
                    out.append(M3U8.replaceURI(line, with: name)); continue
                }
                let name = isKey ? "keys/key_\(keyFiles.count).key"
                                 : "segments/init_\(mapFiles.count).\(M3U8.initExt(abs))"
                let data = try await HLSNet.data(abs)
                guard !data.isEmpty else { throw URLError(.zeroByteResource) }
                try data.write(to: dir.appendingPathComponent(name), options: .atomic)
                if isKey { keyFiles[k] = name } else { mapFiles[k] = name }
                out.append(M3U8.replaceURI(line, with: name))
                continue
            }
            guard let abs = URL(string: line, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
            if let existing = urlToFile[abs.absoluteString] {
                out.append(existing)
            } else {
                let name = String(format: "segments/%05d.%@", segs.count, M3U8.segmentExt(abs, fmp4: fmp4))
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

        // ⭐ 重建时分片数变了 → 旧编号分片对不上，必须清掉（同数量视为同一份，保留进度）
        if oldCount > 0, oldCount != segs.count {
            let segDir = dir.appendingPathComponent("segments")
            for f in (try? fm.contentsOfDirectory(atPath: segDir.path)) ?? []
            where f.range(of: #"^\d{5}\."#, options: .regularExpression) != nil {
                try? fm.removeItem(at: segDir.appendingPathComponent(f))
            }
        }

        try out.joined(separator: "\n").write(to: localList, atomically: true, encoding: .utf8)
        let dump = segs.map { [$0.url.absoluteString, $0.file] }
        try JSONEncoder().encode(dump).write(to: manifest, options: .atomic)

        let scan = Self.scanExisting(dir, segs)
        await setCounts(id: it.id, total: segs.count, done: scan.count, bytes: scan.bytes)
        return segs
    }

    nonisolated private static func scanExisting(_ dir: URL, _ segs: [HLSSegment]) -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        for s in segs {
            let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(s.file).path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            if sz > 0 { count += 1; bytes += sz }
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
           let sz = attrs[.size] as? NSNumber, sz.int64Value > 0 {
            return
        }
        var lastErr: Error?
        for attempt in 0..<3 {
            if await isStale(id, token) { throw CancellationError() }
            do {
                let data = try await HLSNet.data(seg.url)
                guard !data.isEmpty else { throw URLError(.zeroByteResource) }
                if await isStale(id, token) { throw CancellationError() }
                try data.write(to: dest, options: .atomic)
                await bump(id, bytes: Int64(data.count))
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastErr = error
                try? await Task.sleep(nanoseconds: UInt64(400_000_000 * (attempt + 1)))
            }
        }
        throw lastErr ?? URLError(.unknown)
    }

    // MARK: 每秒 tick
    private func tick() {
        flushProgress()
        for it in items where it.state == .downloading {
            let prev = lastBytes[it.id] ?? it.bytes
            let s = Double(max(0, it.bytes - prev))
            if speeds[it.id] != s { speeds[it.id] = s }
            lastBytes[it.id] = it.bytes
        }
        if items.contains(where: { $0.state == .downloading }) { save(throttled: true) }
        updateActivity()
    }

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