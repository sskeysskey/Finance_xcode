// /Users/yanzhang/Coding/Xcode/ONews/ONews/OVideoItemSnapshotStore.swift
// 详情页快照库：详情页拿到完整数据就存一份（LRU 200 条，落盘到 Application Support）。
// 之后从「最近观看」等只带 name/url/cover 的入口进详情页，可直接本地还原完整信息，免网络、零跳变。

import Foundation

extension OVideoItem {
    /// 只有 name/url/image 的"简版"（缺少简介、导演、主演、类型、评分）
    var isSparse: Bool {
        intro == nil && director == nil && cast == nil && types == nil && ratings == nil
    }

    /// 入口给的是简版时，尝试用本地数据还原完整版：收藏 → 快照库 → 原样返回
    /// 必须在主线程调用（要读收藏管理器）
    @MainActor
    static func localFullVersion(of base: OVideoItem) -> OVideoItem {
        guard base.isSparse else { return base }
        if let fav = VideoFavoriteManager.shared.records
            .first(where: { $0.item.url == base.url })?.item, !fav.isSparse {
            return fav
        }
        if let snap = OVideoItemSnapshotStore.shared.lookup(url: base.url), !snap.isSparse {
            return snap
        }
        return base
    }
}

final class OVideoItemSnapshotStore: @unchecked Sendable {
    static let shared = OVideoItemSnapshotStore()

    private struct Entry: Codable {
        var item: OVideoItem
        var savedAt: Date
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []            // 最近使用的在末尾
    private let maxCount = 200
    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "ovideo.snapshot.io", qos: .utility)
    private var writeScheduled = false

    private init() {
        let fm = FileManager.default
        let dir = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                               appropriateFor: nil, create: true)) ?? fm.temporaryDirectory
        fileURL = dir.appendingPathComponent("ovideo_item_snapshots.json")
        load()
    }

    // MARK: 读
    func lookup(url: String) -> OVideoItem? {
        lock.lock(); defer { lock.unlock() }
        return entries[url]?.item
    }

    // MARK: 写（内容没变不写盘）
    func save(_ item: OVideoItem) {
        guard !item.url.isEmpty, !item.isSparse else { return }
        let snap = item.favoriteSnapshot            // 丢掉体积大的 playlist

        lock.lock()
        if let old = entries[item.url]?.item,
           old.hasSameContent(as: snap),
           old.director == snap.director, old.cast == snap.cast, old.types == snap.types {
            touch(item.url)
            lock.unlock()
            return
        }
        entries[item.url] = Entry(item: snap, savedAt: Date())
        touch(item.url)
        while order.count > maxCount {
            let k = order.removeFirst()
            entries.removeValue(forKey: k)
        }
        lock.unlock()
        scheduleWrite()
    }

    // MARK: 内部
    private func touch(_ url: String) {            // 调用时已持锁
        order.removeAll { $0 == url }
        order.append(url)
    }

    private func scheduleWrite() {
        lock.lock()
        if writeScheduled { lock.unlock(); return }
        writeScheduled = true
        lock.unlock()

        ioQueue.asyncAfter(deadline: .now() + 1.0) { [self] in
            lock.lock()
            let list = order.compactMap { entries[$0] }
            writeScheduled = false
            lock.unlock()
            if let data = try? JSONEncoder().encode(list) {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        for e in list.suffix(maxCount) {
            entries[e.item.url] = e
            order.append(e.item.url)
        }
    }
}
