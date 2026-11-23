import Foundation

// ============================================================================
// MARK: - 新闻缓存清理（配图 + 音频播报临时文件）
// 范围：
//   1) Documents/news_images_*/   文章配图（只删里面的文件，保留目录）
//   2) tmp/chunk_*.caf            音频播报分段（TTS 合成产物）
// 不涉及：onews_*.json / 已读记录 / 订阅 / 视频相关
// 全部为 nonisolated 纯文件操作，请在后台线程调用。
// ============================================================================

struct NewsCacheUsage: Sendable, Equatable {
    var imageBytes: Int64 = 0
    var audioBytes: Int64 = 0
    var total: Int64 { imageBytes + audioBytes }
}

struct NewsCacheCleanResult: Sendable {
    var freedImageBytes: Int64 = 0
    var freedAudioBytes: Int64 = 0
    var failedCount = 0
    /// 有播放器处于活跃状态 → 为保护正在使用的分段文件，已跳过音频清理
    var audioSkippedBecausePlaying = false

    var freedTotal: Int64 { freedImageBytes + freedAudioBytes }

    mutating func merge(_ other: NewsCacheCleanResult) {
        freedImageBytes += other.freedImageBytes
        freedAudioBytes += other.freedAudioBytes
        failedCount += other.failedCount
        if other.audioSkippedBecausePlaying { audioSkippedBecausePlaying = true }
    }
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

enum NewsCacheCleaner {
    nonisolated static let imageDirPrefix = "news_images_"
    nonisolated static let audioChunkPrefix = "chunk_"
    nonisolated static let audioChunkExtension = "caf"

    // MARK: 路径枚举
    nonisolated private static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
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

    // MARK: 体积计算（按磁盘实际占用）
    nonisolated private static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey,
                                         .fileAllocatedSizeKey, .fileSizeKey]
        func fileSize(_ u: URL) -> Int64 {
            guard let v = try? u.resourceValues(forKeys: keys) else { return 0 }
            return Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? v.fileSize ?? 0)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return fileSize(url) }

        var total: Int64 = 0
        if let en = FileManager.default.enumerator(at: url,
                                                   includingPropertiesForKeys: Array(keys),
                                                   options: [],
                                                   errorHandler: nil) {
            for case let f as URL in en {
                if (try? f.resourceValues(forKeys: keys))?.isRegularFile == true {
                    total += fileSize(f)
                }
            }
        }
        return total
    }

    nonisolated static func measure() -> NewsCacheUsage {
        var u = NewsCacheUsage()
        for d in imageDirectories() { u.imageBytes += allocatedSize(of: d) }
        for f in audioChunkFiles() { u.audioBytes += allocatedSize(of: f) }
        return u
    }

    // MARK: 清理
    /// 删除所有配图文件，保留 news_images_* 目录本身。
    /// ⚠️ 调用前应先停掉图片下载队列（ResourceManager.clearNewsCache 已处理）
    nonisolated static func clearImages() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        let fm = FileManager.default
        for dir in imageDirectories() {
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                let size = allocatedSize(of: child)
                do {
                    try fm.removeItem(at: child)
                    r.freedImageBytes += size
                } catch {
                    // 已被别处删掉不算失败
                    if fm.fileExists(atPath: child.path) { r.failedCount += 1 }
                }
            }
        }
        return r
    }

    /// 删除 tmp 下的音频分段。有播放器活跃时整体跳过（不会误删正在使用的文件）。
    /// App 启动时也调用它做"残留清扫"（此时一定没有播放器）。
    nonisolated static func clearAudioChunks() -> NewsCacheCleanResult {
        var r = NewsCacheCleanResult()
        if AudioActivityGate.shared.hasActivePlayback {
            r.audioSkippedBecausePlaying = true
            return r
        }
        let fm = FileManager.default
        for f in audioChunkFiles() {
            let size = allocatedSize(of: f)
            do {
                try fm.removeItem(at: f)
                r.freedAudioBytes += size
            } catch {
                if fm.fileExists(atPath: f.path) { r.failedCount += 1 }
            }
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
