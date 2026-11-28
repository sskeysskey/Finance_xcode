import Foundation

// ============================================================================
// MARK: - 缓存清理（新闻配图 / 音频分段 / 视频封面 / 网络缓存 / 视频僵尸文件）
// 范围：
//   1) Documents/news_images_*/            文章配图（只删里面的文件，保留目录）
//   2) tmp/chunk_*.caf                     音频播报分段
//   3) Caches/OVideoCovers（+旧 ovideo_covers） 视频封面磁盘缓存
//   4) URLCache.shared（Cache.db / fsCachedData） 网络响应缓存（走官方 API）
//   5) tmp/CFNetworkDownload_*.tmp         中断下载残留（仅 >10 分钟的）
//   6) Library/com.apple.UserManagedAssets*/ 里"没有任何下载记录引用"的 .movpkg
//      + 文件已丢失的"已下载"空记录
// 绝不触碰：onews_*.json / 已读记录 / 订阅 / 已下载且仍被记录引用的视频
// 全部为 nonisolated 纯文件操作，请在后台线程调用。
// ============================================================================

struct NewsCacheUsage: Sendable, Equatable {
    var imageBytes: Int64 = 0
    var audioBytes: Int64 = 0
    var coverBytes: Int64 = 0          // 视频封面缓存
    var networkBytes: Int64 = 0        // URLCache + 过期下载临时文件
    var videoJunkBytes: Int64 = 0      // 无记录引用的 .movpkg（僵尸文件）
    var videoJunkCount = 0
    var deadRecordCount = 0            // 文件已丢失的"已下载"记录

    // 以下两项【不计入 total】：它们是用户的有效视频，只展示、引导去下载管理
    var videoDownloadedBytes: Int64 = 0
    var videoPartialBytes: Int64 = 0   // 下载中 / 暂停中的局部包

    /// 一键清理可释放的总量
    var total: Int64 { imageBytes + audioBytes + coverBytes + networkBytes + videoJunkBytes }
    var videoBytes: Int64 { videoDownloadedBytes + videoPartialBytes }
}

struct NewsCacheCleanResult: Sendable {
    var freedImageBytes: Int64 = 0
    var freedAudioBytes: Int64 = 0
    var freedCoverBytes: Int64 = 0
    var freedNetworkBytes: Int64 = 0
    var freedVideoJunkBytes: Int64 = 0
    var removedDeadRecords = 0
    /// 待主线程用 deleteDownload 清掉的失效记录 key（由 ResourceManager 处理后清空）
    var deadRecordKeys: [String] = []
    var failedCount = 0
    /// 有播放器处于活跃状态 → 为保护正在使用的分段文件，已跳过音频清理
    var audioSkippedBecausePlaying = false
    /// 有下载任务刚启动、局部包可能还没登记 → 已跳过僵尸视频文件清理
    var videoJunkSkippedBusy = false
    /// 下载记录整体解析失败（疑似异常）→ 为安全起见本轮不删视频文件
    var videoJunkSkippedUnsafe = false

    var freedTotal: Int64 {
        freedImageBytes + freedAudioBytes + freedCoverBytes + freedNetworkBytes + freedVideoJunkBytes
    }

    mutating func merge(_ o: NewsCacheCleanResult) {
        freedImageBytes += o.freedImageBytes
        freedAudioBytes += o.freedAudioBytes
        freedCoverBytes += o.freedCoverBytes
        freedNetworkBytes += o.freedNetworkBytes
        freedVideoJunkBytes += o.freedVideoJunkBytes
        removedDeadRecords += o.removedDeadRecords
        deadRecordKeys += o.deadRecordKeys
        failedCount += o.failedCount
        if o.audioSkippedBecausePlaying { audioSkippedBecausePlaying = true }
        if o.videoJunkSkippedBusy { videoJunkSkippedBusy = true }
        if o.videoJunkSkippedUnsafe { videoJunkSkippedUnsafe = true }
    }
}

/// 下载管理器在【主线程】取的只读快照（值类型），之后的磁盘扫描全部在后台完成
struct VideoAssetSnapshot: Sendable {
    var completedRecordCount = 0
    var completedURLs: [URL] = []          // 已完成且文件存在的 .movpkg
    var partialURLs: [URL] = []            // 下载中/暂停中的局部包
    var referencedPaths: Set<String> = []  // 被引用的规范化路径
    var referencedNames: Set<String> = []  // 被引用的文件名（路径形式不一致时的第二道保险）
    var deadRecordKeys: [String] = []      // 标记"已下载"但文件已不存在的记录
    var hasUnregisteredActiveDownload = false
}

/// 全局"是否有播放器在用分段文件"的线程安全登记簿。
/// AudioPlayerManager 在 isPlaybackActive 变化 / deinit 时登记，清理器据此避免误删。
final class AudioActivityGate: @unchecked Sendable {
    static let shared = AudioActivityGate()
    private let lock = NSLock()
    private var activeIDs = Set<ObjectIdentifier>()
    private init() {}

    func set(_ id: ObjectIdentifier, active: Bool) {
        lock.lock(); defer { lock.unlock() }
        if active { activeIDs.insert(id) } else { activeIDs.remove(id) }
    }

    var hasActivePlayback: Bool {
        lock.lock(); defer { lock.unlock() }
        return !activeIDs.isEmpty
    }
}

// ============================================================================
// MARK: - 视频封面磁盘缓存（自己持有 URLCache，才能被"官方 API"安全清理）
// ============================================================================
enum OCoverDiskCache {
    nonisolated static let directoryName = "OVideoCovers"
    /// 旧版 URLCache(diskPath:) 使用的目录名；新版不再打开它，可整目录删除
    nonisolated static let legacyDirectoryName = "ovideo_covers"
    nonisolated static let memoryCapacity = 16 * 1024 * 1024
    nonisolated static let diskCapacity = 200 * 1024 * 1024
    /// URLCache 的淘汰并不可靠（实测 200MB 上限涨到 1G），超过此值启动时整体清空兜底
    nonisolated static let trimThreshold: Int64 = 400 * 1024 * 1024

    nonisolated static let directory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent(directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    nonisolated static let urlCache = URLCache(memoryCapacity: memoryCapacity,
                                               diskCapacity: diskCapacity,
                                               directory: directory)

    /// 先走官方 API（会正确处理 sqlite），再扫掉 fsCachedData 里可能残留的游离文件
    nonisolated static func clearAll() {
        urlCache.removeAllCachedResponses()
        let fm = FileManager.default
        let fs = directory.appendingPathComponent("fsCachedData", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: fs, includingPropertiesForKeys: nil) {
            for i in items { try? fm.removeItem(at: i) }
        }
    }
}

enum NewsCacheCleaner {
    nonisolated static let imageDirPrefix = "news_images_"
    nonisolated static let audioChunkPrefix = "chunk_"
    nonisolated static let audioChunkExtension = "caf"
    nonisolated static let tempDownloadPrefix = "CFNetworkDownload_"
    /// 临时下载文件超过该时长没被改动 → 判定为死文件（请求最长 30s 超时，10 分钟绰绰有余）
    nonisolated static let staleTempAge: TimeInterval = 10 * 60
    /// .movpkg 内任意文件在此时长内被改动过 → 视为"可能刚创建 / 仍在写入"，不动
    nonisolated static let orphanGraceAge: TimeInterval = 15 * 60

    // MARK: 路径枚举
    nonisolated private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    nonisolated private static var cachesURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
    nonisolated private static var libraryURL: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    }

    nonisolated private static func imageDirectories() -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: documentsURL, includingPropertiesForKeys: keys, options: []) else { return [] }
        return items.filter {
            $0.lastPathComponent.hasPrefix(imageDirPrefix)
                && ((try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true)
        }
    }

    nonisolated private static func audioChunkFiles() -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: nil, options: []) else { return [] }
        return items.filter {
            $0.lastPathComponent.hasPrefix(audioChunkPrefix)
                && $0.pathExtension.lowercased() == audioChunkExtension
        }
    }

    /// 旧版封面缓存目录（Caches/ovideo_covers 或 Caches/<bundleId>/ovideo_covers）
    nonisolated private static func legacyCoverDirectories() -> [URL] {
        let fm = FileManager.default
        var bases = [cachesURL]
        if let subs = try? fm.contentsOfDirectory(at: cachesURL,
                                                  includingPropertiesForKeys: [.isDirectoryKey]) {
            bases += subs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        }
        return bases
            .map { $0.appendingPathComponent(OCoverDiskCache.legacyDirectoryName, isDirectory: true) }
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// URLCache.shared 在磁盘上的文件（只用于统计，清理走官方 API）
    nonisolated private static func sharedURLCacheItems() -> [URL] {
        let fm = FileManager.default
        let names: Set<String> = ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"]
        var bases = [cachesURL]
        if let id = Bundle.main.bundleIdentifier {
            bases.append(cachesURL.appendingPathComponent(id, isDirectory: true))
        }
        var result: [URL] = []
        for base in bases {
            guard let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { continue }
            result += items.filter { names.contains($0.lastPathComponent) }
        }
        return result
    }

    /// 过期的 CFNetworkDownload_*.tmp
    nonisolated private static func staleDownloadTempFiles() -> [URL] {
        let cutoff = Date().addingTimeInterval(-staleTempAge)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: FileManager.default.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey], options: []) else { return [] }
        return items.filter { u in
            guard u.lastPathComponent.hasPrefix(tempDownloadPrefix),
                  u.pathExtension.lowercased() == "tmp" else { return false }
            guard let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate else { return false }   // 取不到时间 → 保守不删
            return m < cutoff
        }
    }

    /// 所有 .movpkg（HLS 离线包）
    nonisolated private static func allAssetPackages() -> [URL] {
        let fm = FileManager.default
        guard let roots = try? fm.contentsOfDirectory(at: libraryURL, includingPropertiesForKeys: nil) else { return [] }
        return roots
            .filter { $0.lastPathComponent.hasPrefix("com.apple.UserManagedAssets") }
            .flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { $0.pathExtension == "movpkg" }
    }

    /// 与 HLSDownloadManager.canonicalPath 完全一致，两边必须同步
    nonisolated private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: 体积 / 最新修改时间（单次枚举同时拿到，按磁盘实际占用）
    nonisolated private static func scanSize(of url: URL) -> (bytes: Int64, newest: Date) {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                         .fileAllocatedSizeKey, .fileSizeKey,
                                         .contentModificationDateKey]
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, .distantPast) }

        func size(_ v: URLResourceValues) -> Int64 {
            Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        }

        let rootValues = try? url.resourceValues(forKeys: keys)
        var newest = rootValues?.contentModificationDate ?? .distantPast
        if !isDir.boolValue { return (rootValues.map(size) ?? 0, newest) }

        var total: Int64 = 0
        if let en = fm.enumerator(at: url,
                                  includingPropertiesForKeys: Array(keys),
                                  options: [],
                                  errorHandler: nil) {
            for case let f as URL in en {
                guard let v = try? f.resourceValues(forKeys: keys) else { continue }
                if let m = v.contentModificationDate, m > newest { newest = m }
                if v.isRegularFile == true { total += size(v) }
            }
        }
        return (total, newest)
    }

    nonisolated private static func allocatedSize(of url: URL) -> Int64 {
        scanSize(of: url).bytes
    }

    /// 返回"删除后文件已不存在"；已被别处删掉不算失败
    nonisolated private static func removeItem(_ url: URL) -> Bool {
        let fm = FileManager.default
        do { try fm.removeItem(at: url); return true }
        catch { return !fm.fileExists(atPath: url.path) }
    }

    // MARK: 僵尸 .movpkg 扫描
    private struct OrphanScan {
        var packages: [(url: URL, bytes: Int64)] = []
        var referencesBroken = false
    }

    nonisolated private static func scanOrphans(_ v: VideoAssetSnapshot) -> OrphanScan {
        var scan = OrphanScan()
        let all = allAssetPackages()
        guard !all.isEmpty else { return scan }

        // 有"已完成"记录，却一个都解析不出来 → 书签体系疑似整体异常，这一轮不敢动文件
        if v.completedRecordCount > 0, v.completedURLs.isEmpty {
            scan.referencesBroken = true
            return scan
        }

        let cutoff = Date().addingTimeInterval(-orphanGraceAge)
        for pkg in all {
            if v.referencedPaths.contains(canonicalPath(pkg)) { continue }
            if v.referencedNames.contains(pkg.lastPathComponent) { continue }
            let (bytes, newest) = scanSize(of: pkg)
            if newest > cutoff { continue }          // 太新：可能刚创建 / 仍在写入
            scan.packages.append((pkg, bytes))
        }
        return scan
    }

    // =========================================================================
    // MARK: 体积计算
    // =========================================================================
    nonisolated static func measure(video: VideoAssetSnapshot) -> NewsCacheUsage {
        var u = NewsCacheUsage()
        for d in imageDirectories() { u.imageBytes += allocatedSize(of: d) }
        for f in audioChunkFiles() { u.audioBytes += allocatedSize(of: f) }

        u.coverBytes = allocatedSize(of: OCoverDiskCache.directory)
        for d in legacyCoverDirectories() { u.coverBytes += allocatedSize(of: d) }

        for i in sharedURLCacheItems() { u.networkBytes += allocatedSize(of: i) }
        for f in staleDownloadTempFiles() { u.networkBytes += allocatedSize(of: f) }

        for p in video.completedURLs { u.videoDownloadedBytes += allocatedSize(of: p) }
        for p in video.partialURLs { u.videoPartialBytes += allocatedSize(of: p) }

        let orphans = scanOrphans(video)
        u.videoJunkCount = orphans.packages.count
        u.videoJunkBytes = orphans.packages.reduce(0) { $0 + $1.bytes }
        u.deadRecordCount = video.deadRecordKeys.count
        return u
    }

    // =========================================================================
    // MARK: 清理
    // =========================================================================
    /// 一键清理入口（后台线程调用）。
    /// ⚠️ 调用前应先停掉图片下载队列（ResourceManager.clearNewsCache 已处理）
    nonisolated static func clearAll(video: VideoAssetSnapshot) -> NewsCacheCleanResult {
        var r = clearImages()
        r.merge(clearAudioChunks())
        r.merge(clearLegacyCoverDirectories())
        r.merge(clearCurrentCoverCache())
        r.merge(clearNetworkCaches())
        r.merge(clearVideoJunk(video: video))
        return r
    }

    /// App 启动清扫：此时没有播放器、没有下载，只做"绝对安全"的事。
    /// ★ 不做僵尸视频清理（冷启动恢复是异步的，只在用户手动清理时执行）
    nonisolated static func launchSweep() -> NewsCacheCleanResult {
        var r = clearAudioChunks()
        r.merge(clearStaleDownloadTemp())
        r.merge(clearLegacyCoverDirectories())
        r.merge(trimCoverCacheIfNeeded())
        return r
    }

    /// 删除所有配图文件，保留 news_images_* 目录本身。
    nonisolated static func clearImages() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        let fm = FileManager.default
        for dir in imageDirectories() {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                let size = allocatedSize(of: child)
                if removeItem(child) { r.freedImageBytes += size } else { r.failedCount += 1 }
            }
        }
        return r
    }

    /// 删除 tmp 下的音频分段。有播放器活跃时整体跳过。
    nonisolated static func clearAudioChunks() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        if AudioActivityGate.shared.hasActivePlayback {
            r.audioSkippedBecausePlaying = true
            return r
        }
        for f in audioChunkFiles() {
            let size = allocatedSize(of: f)
            if removeItem(f) { r.freedAudioBytes += size } else { r.failedCount += 1 }
        }
        return r
    }

    /// 旧版 ovideo_covers：新版代码不再打开它，整目录删除是安全的
    nonisolated static func clearLegacyCoverDirectories() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        for dir in legacyCoverDirectories() {
            let size = allocatedSize(of: dir)
            if removeItem(dir) { r.freedCoverBytes += size } else { r.failedCount += 1 }
        }
        return r
    }

    /// 当前封面缓存：只能走 URLCache API
    nonisolated static func clearCurrentCoverCache() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        let before = allocatedSize(of: OCoverDiskCache.directory)
        OCoverDiskCache.clearAll()
        let after = allocatedSize(of: OCoverDiskCache.directory)
        r.freedCoverBytes = max(0, before - after)
        return r
    }

    nonisolated static func trimCoverCacheIfNeeded() -> NewsCacheCleanResult {
        guard allocatedSize(of: OCoverDiskCache.directory) > OCoverDiskCache.trimThreshold else {
            return NewsCacheCleanResult()
        }
        return clearCurrentCoverCache()
    }

    /// 过期的 CFNetworkDownload_*.tmp
    nonisolated static func clearStaleDownloadTemp() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        for f in staleDownloadTempFiles() {
            let size = allocatedSize(of: f)
            if removeItem(f) { r.freedNetworkBytes += size } else { r.failedCount += 1 }
        }
        return r
    }

    /// URLCache.shared（官方 API，绝不直接删 Cache.db*） + 过期临时下载文件
    nonisolated static func clearNetworkCaches() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        let before = sharedURLCacheItems().reduce(Int64(0)) { $0 + allocatedSize(of: $1) }
        URLCache.shared.removeAllCachedResponses()
        let after = sharedURLCacheItems().reduce(Int64(0)) { $0 + allocatedSize(of: $1) }
        r.freedNetworkBytes = max(0, before - after)
        r.merge(clearStaleDownloadTemp())
        return r
    }

    /// 僵尸视频文件：只删"没有任何记录引用 + 超过宽限期"的 .movpkg。
    /// 同时把"文件已丢失的已下载记录"的 key 交还给调用方（主线程用 deleteDownload 清）。
    nonisolated static func clearVideoJunk(video v: VideoAssetSnapshot) -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        r.deadRecordKeys = v.deadRecordKeys          // 只删记录，不动文件，安全

        if v.hasUnregisteredActiveDownload {
            r.videoJunkSkippedBusy = true
            return r
        }
        let scan = scanOrphans(v)
        if scan.referencesBroken {
            r.videoJunkSkippedUnsafe = true
            return r
        }
        for item in scan.packages {
            if removeItem(item.url) { r.freedVideoJunkBytes += item.bytes } else { r.failedCount += 1 }
        }
        return r
    }

    // MARK: 展示
    nonisolated static func format(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: max(0, bytes))
    }
}