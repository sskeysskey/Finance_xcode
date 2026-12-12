import SwiftUI

// MARK: - ⭐ 系列 / 季 解析辅助（全局）
// ============================================================
// 【可配置区】改这里就能调整归类行为，改完不用动任何其它代码
// ============================================================

/// 副标题分隔符：出现这些符号时，符号「前面」视为系列名，「后面」视为副标题。
/// 默认只放冒号（最安全）。如果你确认库里 "杰森·伯恩" 这类人名片名不多，
/// 可以自行加上 "·"、"—"、"－"，加了之后 "星球大战—新希望" 之类也能归类。
let videoSubtitleSeparators: Set<Character> = ["：", ":"]

/// 【手动映射表 · 最高优先级】自动规则搞不定、或想强制指定顺序时写这里。
/// title  = 片名原文（比较时会自动 trim / 去空格 / 半角冒号→全角，所以随便写）
/// base   = 系列基础名（必须和同系列其它片解析出的 base 完全一致）
/// season = 序号；写 nil 表示"序号未知"，会排在该系列最后
let videoSeriesOverrides: [(title: String, base: String, season: Int?)] = [
    // ⬇⬇⬇ 你要的效果：海洋奇缘：启航 = 海洋奇缘系列第 3 部
    ("海洋奇缘：启航", "海洋奇缘", 3),

    // 更多示例（按需打开）：
    // ("蜘蛛侠：英雄归来",     "蜘蛛侠",   4),
    // ("蜘蛛侠：英雄远征",     "蜘蛛侠",   5),
    // ("蜘蛛侠：英雄无归",     "蜘蛛侠",   6),
    // ("狮子王：木法沙传奇",   "狮子王",   nil),   // 序号未知 → 排最后
]

/// 【禁止拆分名单】写进来的"系列名"不会被当成系列去做副标题拆分，
/// 用于防止误关联（例如库里恰好有一部叫《怪物》的片，又有《怪物：xxx》但两者无关）。
/// 写的是分隔符前面那一段，比较时同样会做归一化。
let videoSeriesNoSplitBases: Set<String> = [
    // "怪物",
    // "我是谁",
]

// ============================================================
// 【实现区】一般不需要改（⭐ 性能版：正则预编译 + 结果缓存，线程安全）
// ============================================================

func normalizedTitleKey(_ s: String) -> String {
    s.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: ":",  with: "：")
        .replacingOccurrences(of: " ",  with: "")
        .replacingOccurrences(of: "\u{3000}", with: "")
}

private let videoSeriesOverrideMap: [String: (base: String, season: Int?)] = {
    var m: [String: (base: String, season: Int?)] = [:]
    for o in videoSeriesOverrides { m[normalizedTitleKey(o.title)] = (o.base, o.season) }
    return m
}()

private let videoSeriesNoSplitKeys: Set<String> = Set(videoSeriesNoSplitBases.map { normalizedTitleKey($0) })

enum VideoSeriesMarker {
    case manual, explicitSeason, roman, arabic, chinese, subtitleOnly, none
}

struct VideoSeriesInfo {
    let raw: String
    let base: String
    let season: Int?
    let subtitle: String?
    let marker: VideoSeriesMarker
    var seasonSortKey: Int { season ?? Int.max }
}

/// ⭐ 预编译正则（NSRegularExpression 匹配是线程安全的）
private enum VideoRegex {
    static let explicitSeason = make("第\\s*([0-9零一二三四五六七八九十百]+)\\s*[季部]")
    static let romanSuffix    = make("^(.*?)\\s*([IVXL]{1,7})$")
    static let arabicSuffix   = make("^(\\D+?)([0-9]{1,3})(?:[：:\\s\\-—·].*)?$")
    static let chineseSuffix  = make("^(.*?[^零一二三四五六七八九十])([零一二三四五六七八九十]{1,3})$")
    static let languageSuffix = make("^(.*?)[\\s\\-_·]?(国语|粤语|普通话|国粤双语|英语|双语)(?:版)?$")
    static let episodeSxE     = make("(?i)S(\\d{1,2})\\s*E(?:P)?(\\d{1,4})")
    static let episodeCnSE    = make("第\\s*([0-9零一二三四五六七八九十]+)\\s*[季部].*?第\\s*([0-9零一二三四五六七八九十]+)\\s*集")
    private static func make(_ p: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: p) }
}

private func firstMatch(_ re: NSRegularExpression?, in s: String) -> NSTextCheckingResult? {
    guard let re else { return nil }
    return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
}

func chineseNumeralToInt(_ raw: String) -> Int? {
    let s = raw.trimmingCharacters(in: .whitespaces)
    if let n = Int(s) { return n }
    let map: [Character: Int] = ["零":0,"一":1,"二":2,"三":3,"四":4,"五":5,
                                 "六":6,"七":7,"八":8,"九":9,"十":10]
    let chars = Array(s)
    guard !chars.isEmpty else { return nil }
    if s == "十" { return 10 }
    if let idx = chars.firstIndex(of: "十") {
        let before = chars[..<idx]
        let after  = chars[(idx+1)...]
        let tens = before.isEmpty ? 1 : (map[before.first!] ?? 0)
        let ones = after.isEmpty ? 0 : (map[after.first!] ?? 0)
        return tens * 10 + ones
    }
    var val = 0
    for ch in chars {
        guard let d = map[ch] else { return nil }
        val = val * 10 + d
    }
    return val
}

func romanNumeralToInt(_ raw: String) -> Int? {
    let map: [Character: Int] = ["I":1,"V":5,"X":10,"L":50,"C":100,"D":500,"M":1000]
    let chars = Array(raw.uppercased())
    guard !chars.isEmpty else { return nil }
    var total = 0, prev = 0
    for ch in chars.reversed() {
        guard let v = map[ch] else { return nil }
        if v < prev { total -= v } else { total += v; prev = v }
    }
    return total > 0 ? total : nil
}

private func splitSeriesSubtitle(_ name: String) -> (head: String, subtitle: String?) {
    guard let idx = name.firstIndex(where: { videoSubtitleSeparators.contains($0) }) else {
        return (name, nil)
    }
    let head = String(name[name.startIndex..<idx]).trimmingCharacters(in: .whitespaces)
    let sub  = String(name[name.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
    guard head.count >= 2, !sub.isEmpty else { return (name, nil) }
    if videoSeriesNoSplitKeys.contains(normalizedTitleKey(head)) { return (name, nil) }
    return (head, sub)
}

private func seasonByLanguageSuffix(_ name: String) -> (base: String, lang: String)? {
    guard let m = firstMatch(VideoRegex.languageSuffix, in: name),
          let b = Range(m.range(at: 1), in: name),
          let l = Range(m.range(at: 2), in: name) else { return nil }
    let base = String(name[b]).trimmingCharacters(in: .whitespaces)
    guard base.count >= 2 else { return nil }
    return (base, String(name[l]).trimmingCharacters(in: .whitespaces))
}

private func seasonByExplicitMarker(_ name: String) -> (base: String, season: Int)? {
    guard let m = firstMatch(VideoRegex.explicitSeason, in: name),
          let numRange = Range(m.range(at: 1), in: name),
          let matchRange = Range(m.range, in: name),
          let season = chineseNumeralToInt(String(name[numRange])) else { return nil }
    var base = name
    base.removeSubrange(matchRange)
    base = base.trimmingCharacters(in: .whitespaces)
    guard !base.isEmpty else { return nil }
    return (base, season)
}

private func seasonByRomanSuffix(_ name: String) -> (base: String, season: Int)? {
    guard let m = firstMatch(VideoRegex.romanSuffix, in: name),
          let b = Range(m.range(at: 1), in: name),
          let r = Range(m.range(at: 2), in: name) else { return nil }
    let base = String(name[b]).trimmingCharacters(in: .whitespaces)
    guard !base.isEmpty else { return nil }
    if let last = base.last, last.isLetter, last.isASCII { return nil }
    guard let season = romanNumeralToInt(String(name[r])), season >= 1, season <= 39 else { return nil }
    return (base, season)
}

private func seasonByArabicSuffix(_ name: String) -> (base: String, season: Int)? {
    guard let m = firstMatch(VideoRegex.arabicSuffix, in: name),
          let b = Range(m.range(at: 1), in: name),
          let n = Range(m.range(at: 2), in: name) else { return nil }
    let base = String(name[b]).trimmingCharacters(in: .whitespaces)
    guard !base.isEmpty, let season = Int(String(name[n])), season >= 1, season <= 99 else { return nil }
    return (base, season)
}

private func seasonByChineseSuffix(_ name: String) -> (base: String, season: Int)? {
    guard let m = firstMatch(VideoRegex.chineseSuffix, in: name),
          let b = Range(m.range(at: 1), in: name),
          let n = Range(m.range(at: 2), in: name) else { return nil }
    let base = String(name[b]).trimmingCharacters(in: .whitespaces)
    guard !base.isEmpty, let season = chineseNumeralToInt(String(name[n])),
          season >= 1, season <= 99 else { return nil }
    return (base, season)
}

/// ⭐ 解析结果缓存（加锁，可在后台线程使用）
private final class VideoSeriesInfoCache: @unchecked Sendable {
    static let shared = VideoSeriesInfoCache()
    private let lock = NSLock()
    private var storage: [String: VideoSeriesInfo] = [:]
    func get(_ k: String) -> VideoSeriesInfo? {
        lock.lock(); defer { lock.unlock() }
        return storage[k]
    }
    func set(_ v: VideoSeriesInfo, for k: String) {
        lock.lock(); defer { lock.unlock() }
        if storage.count > 4000 { storage.removeAll(keepingCapacity: true) }
        storage[k] = v
    }
}

func videoSeriesInfo(from name: String) -> VideoSeriesInfo? {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let hit = VideoSeriesInfoCache.shared.get(trimmed) { return hit }
    let info = computeVideoSeriesInfo(trimmed)
    VideoSeriesInfoCache.shared.set(info, for: trimmed)
    return info
}

private func computeVideoSeriesInfo(_ trimmed: String) -> VideoSeriesInfo {
    if let ov = videoSeriesOverrideMap[normalizedTitleKey(trimmed)] {
        return VideoSeriesInfo(raw: trimmed, base: ov.base, season: ov.season,
                               subtitle: splitSeriesSubtitle(trimmed).subtitle, marker: .manual)
    }
    let (head, subtitle) = splitSeriesSubtitle(trimmed)
    if let r = seasonByExplicitMarker(head) {
        return VideoSeriesInfo(raw: trimmed, base: r.base, season: r.season, subtitle: subtitle, marker: .explicitSeason)
    }
    if let r = seasonByRomanSuffix(head) {
        return VideoSeriesInfo(raw: trimmed, base: r.base, season: r.season, subtitle: subtitle, marker: .roman)
    }
    if let r = seasonByArabicSuffix(head) {
        return VideoSeriesInfo(raw: trimmed, base: r.base, season: r.season, subtitle: subtitle, marker: .arabic)
    }
    if let r = seasonByChineseSuffix(head) {
        return VideoSeriesInfo(raw: trimmed, base: r.base, season: r.season, subtitle: subtitle, marker: .chinese)
    }
    if let r = seasonByLanguageSuffix(head) {
        return VideoSeriesInfo(raw: trimmed, base: r.base, season: nil, subtitle: r.lang, marker: .subtitleOnly)
    }
    if let sub = subtitle {
        return VideoSeriesInfo(raw: trimmed, base: head, season: nil, subtitle: sub, marker: .subtitleOnly)
    }
    return VideoSeriesInfo(raw: trimmed, base: trimmed, season: 1, subtitle: nil, marker: .none)
}

func videoSeasonInfo(from name: String) -> (base: String, season: Int)? {
    guard let info = videoSeriesInfo(from: name) else { return nil }
    return (info.base, info.season ?? 999)
}

// MARK: - ⭐ 单集名解析
struct VideoEpisodeParse {
    let season: Int?
    let episode: Int?
    let normalizedKey: String
}

func parseVideoEpisodeKey(_ key: String) -> VideoEpisodeParse {
    let t = key.trimmingCharacters(in: .whitespacesAndNewlines)
    if let m = firstMatch(VideoRegex.episodeSxE, in: t),
       let s = Range(m.range(at: 1), in: t), let e = Range(m.range(at: 2), in: t),
       let sn = Int(t[s]), let en = Int(t[e]) {
        return VideoEpisodeParse(season: sn, episode: en, normalizedKey: "s\(sn)_e\(en)")
    }
    if let m = firstMatch(VideoRegex.episodeCnSE, in: t),
       let s = Range(m.range(at: 1), in: t), let e = Range(m.range(at: 2), in: t),
       let sn = chineseNumeralToInt(String(t[s])), let en = chineseNumeralToInt(String(t[e])) {
        return VideoEpisodeParse(season: sn, episode: en, normalizedKey: "s\(sn)_e\(en)")
    }
    let digits = t.filter { $0.isNumber }
    if !digits.isEmpty, let n = Int(digits) {
        return VideoEpisodeParse(season: nil, episode: n, normalizedKey: "e\(n)")
    }
    return VideoEpisodeParse(season: nil, episode: nil, normalizedKey: t)
}

/// ⭐ 线路排序：目标季有效集数多者优先 → 画质 → 原始顺序。纯函数，可在后台线程执行
func rankVideoChannels(_ channels: [OVideoChannel], itemName: String?) -> [OVideoChannel] {
    let nameSeason = itemName.flatMap { videoSeriesInfo(from: $0)?.season }
    struct Scored { let index: Int; let channel: OVideoChannel; let count: Int; let quality: Int }

    let scored = channels.enumerated().map { idx, ch -> Scored in
        var seasonToEpisodes: [Int: Set<Int>] = [:]
        var plain = Set<String>()
        var hasLow = false, hasHigh = false
        for key in ch.episodes.keys {
            let p = parseVideoEpisodeKey(key)
            if let s = p.season { seasonToEpisodes[s, default: []].insert(p.episode ?? 0) }
            else { plain.insert(p.normalizedKey) }
            let u = key.uppercased()
            if !hasLow, u.contains("TC") || u.contains("TS") || u.contains("HC") || u.contains("抢先") { hasLow = true }
            if !hasHigh, u.contains("HD") || u.contains("正片") { hasHigh = true }
        }
        let count: Int
        if !seasonToEpisodes.isEmpty {
            let target: Int
            if let s = nameSeason, seasonToEpisodes[s] != nil { target = s }
            else { target = seasonToEpisodes.keys.max() ?? 1 }
            count = seasonToEpisodes[target]?.count ?? 0
        } else {
            count = plain.count
        }
        return Scored(index: idx, channel: ch, count: count, quality: hasLow ? 0 : (hasHigh ? 2 : 1))
    }
    return scored.sorted { a, b in
        if a.count != b.count { return a.count > b.count }
        if a.quality != b.quality { return a.quality > b.quality }
        return a.index < b.index
    }.map(\.channel)
}

// MARK: - 视频详情页
struct VideoDetailView: View {
    @State private var item: OVideoItem
    let dataManager: OVideoDataManager
    var playSource: String = "unknown"
    private let downloadManager = HLSDownloadManager.shared
    @ObservedObject private var downloadIndex = HLSDownloadManager.shared.statusIndex  // ⭐ 只在"已缓存/占用"成员变化时刷新
    private let network = NetworkMonitor.shared
    @AppStorage("isGlobalEnglishMode") private var isGlobalEnglishMode = false

    @AppStorage("OVideo_IsEpisodeAscending") private var isEpisodeAscending = true
    @AppStorage("hasSeenPlaylistLineHint") private var hasSeenPlaylistLineHint = false
    @State private var showLineHint = false

    @State private var selectedChannelIndex = 0
    @EnvironmentObject var authManager: AuthManager
    @State private var showSubscriptionSheet = false
    @State private var navigateToPlayer = false
    @State private var showLoginAlert = false
    
    @ObservedObject private var quotaManager = FreeQuotaManager.shared
    @State private var showConsumeConfirm = false
    @State private var consumeRemaining = 0
    @State private var pendingEpisode: (name: String, url: String)? = nil
    @State private var showQuotaExhaustedAlert = false

    // ⭐ 新人礼包欢迎提示
    @State private var showBonusWelcome = false
    @State private var bonusWelcomeAmount = 0

    // 搜索跳转
    @State private var navigateToSearch = false
    @State private var searchKeyword = ""

    // 批量下载
    @State private var showBatchDownloadSheet = false
    @State private var navigateToCacheView = false

    // ⭐ 单集直接下载相关状态
    @State private var pendingDownloadEpisode: (name: String, url: String)? = nil
    @State private var showDLConsumeConfirm = false
    @State private var showDLQuotaExhausted = false
    @State private var showDLCellularAlert = false
    @State private var chargeOnPlayURL: String? = nil          // ⭐ 播放成功后才扣点
    @State private var pendingDownloadNeedsCharge = false      // ⭐ 下载成功后才扣点

    @State private var selectedEpisode: (name: String, url: String)? = nil
    @State private var loadedChannels: [OVideoChannel] = []
    @State private var isLoadingPlaylist = true
    @State private var sortedChannels: [OVideoChannel] = []   // ⭐ 排序结果只算一次
    // ⭐ 收藏
    @ObservedObject private var favorites = VideoFavoriteManager.shared
    @AppStorage(FavoriteTip.seenKey) private var hasSeenFavoriteTip = false
    @State private var heartBounce = 0
    @State private var showFavoriteTip = false

    // ⭐ 同系列其它季
    @State private var seasonSiblings: [OVideoItem] = []
    @State private var selectedSeasonItem: OVideoItem? = nil
    @State private var navigateToSeason = false

    private var sortedPlaylist: [OVideoChannel] { sortedChannels }
    
    private var isMultiEpisodeVideo: Bool {
        if let firstChannel = loadedChannels.first {
            return firstChannel.episodes.count > 1
        }
        return false
    }

    private var cachedOriginalURLs: Set<String> { downloadIndex.cachedKeys }
    
    init(item: OVideoItem, dataManager: OVideoDataManager, playSource: String = "unknown") {
        // ⭐ 入口给的是简版（如「最近观看」）→ 先用本地收藏 / 快照库还原完整信息，瞬间显示，不再等网络
        let initial: OVideoItem = item.isSparse
            ? MainActor.assumeIsolated { OVideoItem.localFullVersion(of: item) }
            : item
        _item = State(initialValue: initial)
        self.dataManager = dataManager
        self.playSource = playSource
    }
    
    var body: some View {
        ZStack {
            blurBackgroundSection
            
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    headerSection
                    seasonSection
                    playlistSection
                    detailsSection
                    Spacer(minLength: 40)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if showFavoriteTip {
                FavoriteTipBubble(text: FavoriteTip.text(isGlobalEnglishMode)) {
                    withAnimation(.easeInOut) { showFavoriteTip = false }
                }
                .padding(.trailing, 8)
                .padding(.top, 2)
                .transition(.scale(scale: 0.6, anchor: .topTrailing).combined(with: .opacity))
                .zIndex(10)
            }
        }
        // ⭐ 切换到其它季的详情页
        .navigationDestination(isPresented: $navigateToSeason) {
            if let s = selectedSeasonItem {
                VideoDetailView(item: s, dataManager: dataManager, playSource: playSource)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                navTitleView
            }
            ToolbarItem(placement: .topBarTrailing) {
                favoriteButton
            }
        }
        .navigationDestination(isPresented: $navigateToPlayer) {
            if let episode = selectedEpisode, selectedChannelIndex < sortedPlaylist.count {
                let channel = sortedPlaylist[selectedChannelIndex]
                VideoPlayerPageView(
                    episodeURL: episode.url,
                    videoTitle: "\(item.name) · \(episode.name)",
                    coverImage: item.image,
                    channelName: channel.name,
                    episodeName: episode.name,
                    sourceURL: item.url,
                    episodes: channel.episodeItems(ascending: isEpisodeAscending),
                    playSource: playSource,
                    chargeOnPlayKey: chargeOnPlayURL == episode.url ? episode.url : nil,
                    channels: sortedPlaylist
                )
            }
        }
        .navigationDestination(isPresented: $navigateToCacheView) {
            MyVideoHubView(initialTab: .downloads)
        }
        // ⭐ 点击导演 / 主演名字 → 以该名字为关键词进入搜索页（修复：此前缺少目的地，点了没反应）
        .navigationDestination(isPresented: $navigateToSearch) {
            VideoSearchTabView(dataManager: dataManager,
                               initialKeyword: searchKeyword,
                               autoFocus: false)
        }
        .sheet(isPresented: $showSubscriptionSheet) {
            SubscriptionView()
        }
        // ⭐ 批量下载：半屏（可上拖到全屏）
        .sheet(isPresented: $showBatchDownloadSheet) {
            if selectedChannelIndex < sortedPlaylist.count {
                BatchDownloadView(
                    item: item,
                    channel: sortedPlaylist[selectedChannelIndex],
                    channelDisplayName: isGlobalEnglishMode
                        ? "Line \(selectedChannelIndex + 1)"
                        : "线路 \(selectedChannelIndex + 1)",
                    isAscending: isEpisodeAscending,
                    onStartDownloads: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            navigateToCacheView = true
                        }
                    }
                )
                .environmentObject(authManager)
                .presentationDetents([.medium, .large])   // ⭐ 半屏 + 可拖全屏
                .presentationDragIndicator(.visible)       // ⭐ 顶部拖动条
            }
        }
        .onDisappear {
            ReviewManager.shared.recordVideoInteraction()
        }
        // ⭐ 消耗确认：文案更清晰（区分赠送/每日 + 剩余构成）
        .alert(isGlobalEnglishMode ? "Use 1 Free Pass" : "使用免费点数",
            isPresented: $showConsumeConfirm) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Confirm" : "确认使用") {
                Task { await consumeAndPlay() }
            }
        } message: {
            Text(quotaManager.consumeSourceNote(english: isGlobalEnglishMode)
                 + "\n" + quotaManager.remainingSummary(english: isGlobalEnglishMode)
                 + "\n" + VideoChargeService.playNote(english: isGlobalEnglishMode))
        }
        .alert(isGlobalEnglishMode
            ? "Free Passes Used Up"
            : "今日免费额度不足",
            isPresented: $showQuotaExhaustedAlert) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Subscribe" : "订阅") {
                showSubscriptionSheet = true
            }
        } message: {
            Text(isGlobalEnglishMode
                ? "You've used all your passes for now. Come back tomorrow for more free daily passes, or subscribe for unlimited access."
                : "您的免费点数已用完，明天可再领取每日免费点数，订阅后即可无限畅享所有视频。")
        }
        // ⭐ 单集直接下载：点数确认
        .alert(isGlobalEnglishMode ? "Use 1 Free Pass" : "使用免费点数",
            isPresented: $showDLConsumeConfirm) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Confirm" : "确认使用") {
                Task { await confirmDirectDownloadConsume() }
            }
        } message: {
            Text(quotaManager.remainingSummary(english: isGlobalEnglishMode)
                 + "\n" + VideoChargeService.downloadNote(english: isGlobalEnglishMode))
        }
        // ⭐ 单集直接下载：额度不足
        .alert(isGlobalEnglishMode ? "Not Enough Passes" : "免费点数不足",
            isPresented: $showDLQuotaExhausted) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Subscribe" : "订阅") {
                showSubscriptionSheet = true
            }
        } message: {
            Text(isGlobalEnglishMode
                ? "You need 1 pass to download. Subscribe for unlimited access."
                : "下载需消耗 1 点，当前额度不足。订阅后即可无限畅享所有视频。")
        }
        // ⭐ 单集直接下载：蜂窝网络提示
        .alert(isGlobalEnglishMode ? "Cellular Network Warning" : "蜂窝网络提示",
            isPresented: $showDLCellularAlert) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Download Anyway" : "允许并下载") {
                if let ep = pendingDownloadEpisode { performDirectDownload(ep) }
            }
        } message: {
            Text(isGlobalEnglishMode
                ? "You are on a cellular network. Downloading will use mobile data. Continue?"
                : "当前处于蜂窝网络，下载将消耗流量，是否继续？")
        }
        // ⭐ 新人礼包欢迎弹窗
        .alert(isGlobalEnglishMode ? "Welcome Gift 🎉" : "新人礼包 🎉",
            isPresented: $showBonusWelcome) {
            Button(isGlobalEnglishMode ? "Awesome" : "好的") {
                quotaManager.clearBonusWelcome()
            }
        } message: {
            Text(isGlobalEnglishMode
                ? "As a new member you've received \(bonusWelcomeAmount) welcome passes, plus \(quotaManager.dailyQuota) free passes every day. Welcome passes are used first!"
                : "欢迎光临！已一次性赠送你 \(bonusWelcomeAmount) 个免费点数，另外每天还可免费领取 \(quotaManager.dailyQuota) 点。")
        }
        .alert(isGlobalEnglishMode ? "Sign in to Watch Free" : "登录后免费观看",
            isPresented: $showLoginAlert) {
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
            Button(isGlobalEnglishMode ? "Sign in with Apple" : "登录") {
                authManager.signInWithApple()
            }
        } message: {
            Text(isGlobalEnglishMode
                ? "Sign in (free, no purchase needed) to get a welcome gift plus free daily passes."
                : "登录后即可领取新人礼包和每日免费观看点数，登录无需付费。")
        }
        .onChange(of: authManager.isLoggedIn) { _, loggedIn in
            if loggedIn {
                Task { await quotaManager.refresh(userId: FreeQuotaManager.currentUserId(auth: authManager)) }
            }
        }
        // ⭐ 监听礼包发放（会员不弹礼包，直接清除）
        .onChange(of: quotaManager.pendingBonusWelcome) { _, v in
            guard v > 0 else { return }
            if authManager.isSubscribed {
                quotaManager.clearBonusWelcome()
            } else {
                bonusWelcomeAmount = v
                showBonusWelcome = true
            }
        }
        .task { await initialLoad() }
    }

    // MARK: - ⭐ 收藏
    private var favoriteButton: some View {
        let isFav = favorites.isFavorite(item.url)
        return Button { toggleFavorite() } label: {
            Image(systemName: isFav ? "heart.fill" : "heart")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(isFav ? Color.orange : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: heartBounce)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(isFav ? (isGlobalEnglishMode ? "Remove from Favorites" : "取消收藏")
                                  : (isGlobalEnglishMode ? "Add to Favorites" : "收藏"))
    }

    private func toggleFavorite() {
        let added = favorites.toggle(item)
        heartBounce += 1
        OVideoHaptics.favorite(added)
        OVideoHUD.shared.showFavorite(added: added)
        if !added, showFavoriteTip { withAnimation { showFavoriteTip = false } }
        guard added, !hasSeenFavoriteTip else { return }
        hasSeenFavoriteTip = true
        withAnimation(.spring(response: 0.4, dampingFraction: 0.75).delay(0.25)) { showFavoriteTip = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) {
            withAnimation(.easeInOut) { showFavoriteTip = false }
        }
    }
    
    // MARK: - ⭐ 下载按钮点击：单集直接下载 / 多集弹批量界面
    private func handleDownloadTapped() {
        guard selectedChannelIndex < sortedPlaylist.count else {
            showBatchDownloadSheet = true
            return
        }
        let channel = sortedPlaylist[selectedChannelIndex]
        let eps = channel.sortedEpisodes(ascending: isEpisodeAscending)
        let downloadable = eps.filter { !isEpisodeOccupied($0) }

        // 当前线路只有一个可下载项 → 直接下载，不弹批量界面
        if eps.count == 1, downloadable.count == 1 {
            prepareDirectDownload(downloadable[0])
        } else {
            showBatchDownloadSheet = true
        }
    }

    // MARK: - ⭐ 首屏并行加载（点数 / 剧集列表 / 同系列 三路互不阻塞）
    @MainActor
    private func initialLoad() async {
        favorites.refreshSnapshot(item)
        // ⭐ 拿到完整数据就存快照，供「最近观看」等入口下次瞬间打开
        if !item.isSparse { OVideoItemSnapshotStore.shared.save(item) }
        scheduleLineHintIfNeeded()
        async let q: Void = refreshQuotaAndBonus()
        async let p: Void = loadPlaylistIfNeeded()
        async let s: Void = loadSeasonSiblingsIfNeeded()
        async let h: Void = hydrateItemIfNeeded()
        _ = await (q, p, s, h)
    }

    // MARK: - ⭐ 信息不全时补全（最近观看等入口只带了 name / url / image）
    private var isSparseItem: Bool {
        item.intro == nil && item.director == nil && item.cast == nil
            && item.types == nil && item.ratings == nil
    }

    @MainActor
    private func hydrateItemIfNeeded() async {
        guard isSparseItem else { return }
        let uid = FreeQuotaManager.currentUserId(auth: authManager)
        // 兜底：本地没有快照的老记录，用片名搜索，再按 url 精确匹配
        let results = await dataManager.search(keyword: item.name, userId: uid)
        if Task.isCancelled { return }
        guard let full = results.first(where: { $0.url == item.url }) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { item = full }   // 渐变过渡，不再生硬跳变
        favorites.refreshSnapshot(full)
        OVideoItemSnapshotStore.shared.save(full)                  // ⭐ 下次就是瞬间
    }

    @MainActor
    private func refreshQuotaAndBonus() async {
        await quotaManager.refresh(userId: FreeQuotaManager.currentUserId(auth: authManager))
        guard quotaManager.pendingBonusWelcome > 0 else { return }
        if authManager.isSubscribed {
            quotaManager.clearBonusWelcome()
        } else if !showBonusWelcome {
            bonusWelcomeAmount = quotaManager.pendingBonusWelcome
            showBonusWelcome = true
        }
    }

    @MainActor
    private func loadPlaylistIfNeeded() async {
        guard loadedChannels.isEmpty else { return }
        isLoadingPlaylist = true
        let channels = await dataManager.fetchPlaylist(url: item.url)
        if Task.isCancelled { return }      // ⭐ 页面被推走导致取消 → 不要误显示"洽谈中"，返回后会重拉
        let name = item.name
        let ranked = await Task.detached(priority: .userInitiated) {
            rankVideoChannels(channels, itemName: name)
        }.value
        loadedChannels = channels
        sortedChannels = ranked
        if selectedChannelIndex >= ranked.count { selectedChannelIndex = 0 }
        isLoadingPlaylist = false
    }

    private func scheduleLineHintIfNeeded() {
        guard !hasSeenPlaylistLineHint, !showLineHint else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard !hasSeenPlaylistLineHint else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { showLineHint = true }
        }
    }

    // 判断该集是否已在下载队列或已缓存（与 BatchDownloadView 判定逻辑一致）
    private func isEpisodeOccupied(_ ep: (name: String, url: String)) -> Bool {
        downloadIndex.statusByTitle["\(item.name) · \(ep.name)"] != nil
    }

    // 单集直接下载：先做订阅/点数判断
    private func prepareDirectDownload(_ ep: (name: String, url: String)) {
        pendingDownloadEpisode = ep
        pendingDownloadNeedsCharge = false
        if authManager.isSubscribed || quotaManager.isUnlocked(ep.url) {
            startDirectDownload(ep)
            return
        }
        // ⭐ 预占：在途未扣点的下载也要算进去
        if quotaManager.remaining - downloadManager.pendingChargeCount < 1 {
            showDLQuotaExhausted = true
            return
        }
        showDLConsumeConfirm = true
    }

    /// ⭐ 不再立即扣点：标记"下载成功后扣"
    private func confirmDirectDownloadConsume() async {
        guard let ep = pendingDownloadEpisode else { return }
        pendingDownloadNeedsCharge = true
        startDirectDownload(ep)
    }

    // 网络判断（非 WiFi 先提示）
    private func startDirectDownload(_ ep: (name: String, url: String)) {
        if !network.isWiFi {
            pendingDownloadEpisode = ep
            showDLCellularAlert = true
        } else {
            performDirectDownload(ep)
        }
    }

    // 真正发起下载并跳转缓存页
    private func performDirectDownload(_ ep: (name: String, url: String)) {
        let chargeKey: String? = (pendingDownloadNeedsCharge && !authManager.isSubscribed
                                  && !quotaManager.isUnlocked(ep.url)) ? ep.url : nil
        Task {
            do {
                let realURL = try await OVideoAPI.resolveRealURL(episodeURL: ep.url)
                await MainActor.run {
                    downloadManager.startDownload(
                        urlString: realURL,
                        title: "\(item.name) · \(ep.name)",
                        coverImage: item.image,
                        seriesTitle: item.name,
                        episodeName: ep.name,
                        episodeKey: ep.url,
                        sourceURL: item.url,
                        chargeEpisodeKey: chargeKey
                    )
                }
            } catch {
                // 解析失败忽略，仍跳转缓存页（用户可在缓存页看到状态）
            }
            await MainActor.run {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    navigateToCacheView = true
                }
            }
        }
    }

    // MARK: - ⭐ 加载同系列其它季 / 其它部
    @MainActor private func loadSeasonSiblingsIfNeeded() async {
        guard seasonSiblings.isEmpty,
              let info = videoSeriesInfo(from: item.name),
              info.base.count >= 2 else { return }

        let uid = FreeQuotaManager.currentUserId(auth: authManager)
        // 用「基础名」去搜：海洋奇缘 / 海洋奇缘2 / 海洋奇缘：启航 都会命中
        var results = await dataManager.search(keyword: info.base, userId: uid)
        if !results.contains(where: { $0.url == item.url }) { results.append(item) }

        // 1) 只保留 base 完全相同的
        let sameSeries = results.filter {
            videoSeriesInfo(from: $0.name)?.base == info.base
        }

        // 2) 按 url 去重
        var seenURL = Set<String>()
        let uniqueByURL = sameSeries.filter { seenURL.insert($0.url).inserted }

        // 3) 同名不同源的重复条目只留一个（优先当前项，其次评分高的）
        var byName: [String: OVideoItem] = [:]
        for it in uniqueByURL {
            let key = normalizedTitleKey(it.name)
            guard let exist = byName[key] else { byName[key] = it; continue }
            if exist.url != item.url,
               it.url == item.url || it.bestRating > exist.bestRating {
                byName[key] = it
            }
        }
        var deduped = Array(byName.values)
        if !deduped.contains(where: { $0.url == item.url }) { deduped.append(item) }

        // 4) 排序：有编号的按编号；无编号（如"启航"未指定序号）排最后，内部按上映日期
        let sorted = deduped.sorted { a, b in
            let sa = videoSeriesInfo(from: a.name)?.seasonSortKey ?? Int.max
            let sb = videoSeriesInfo(from: b.name)?.seasonSortKey ?? Int.max
            if sa != sb { return sa < sb }
            let ra = a.releaseSortKey.isEmpty ? "9999" : a.releaseSortKey
            let rb = b.releaseSortKey.isEmpty ? "9999" : b.releaseSortKey
            if ra != rb { return ra < rb }
            return a.name.count < b.name.count
        }

        if Task.isCancelled { return }
        seasonSiblings = sorted.count > 1 ? sorted : []
    }

    /// 该系列里出现过"第X季/第X部"显式标记 → 用"季"，否则（电影续集）用"部"
    private var seasonStyleUsesSeasonWord: Bool {
        seasonSiblings.contains { videoSeriesInfo(from: $0.name)?.marker == .explicitSeason }
    }

    // MARK: - ⭐ 各季/各部 切换区块（FlowLayout 换行，避免拦截边缘返回手势）
    @ViewBuilder
    private var seasonSection: some View {
        if seasonSiblings.count > 1 {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.accentColor)
                    Text(seasonStyleUsesSeasonWord
                         ? (isGlobalEnglishMode ? "All Seasons" : "选择季")
                         : (isGlobalEnglishMode ? "The Series"  : "系列作品"))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.primary)
                    Text("\(seasonSiblings.count)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor))
                }
                .padding(.horizontal, 16)

                FlowLayout(spacing: 12) {
                    ForEach(seasonSiblings, id: \.url) { s in
                        let isCurrent = (s.url == item.url)
                        Button {
                            if !isCurrent {
                                selectedSeasonItem = s
                                navigateToSeason = true
                            }
                        } label: {
                            seasonChip(for: s, isCurrent: isCurrent)
                        }
                        .buttonStyle(.plain)
                        .disabled(isCurrent)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    /// 主标签：第2季 / 第2部 / S2 / Part 2；没编号则直接显示副标题（如"启航"）
    private func seasonLabel(for s: OVideoItem) -> String {
        guard let info = videoSeriesInfo(from: s.name) else { return s.name }
        if let n = info.season {
            if seasonStyleUsesSeasonWord {
                return isGlobalEnglishMode ? "S\(n)" : "第\(n)季"
            }
            return isGlobalEnglishMode ? "Part \(n)" : "第\(n)部"
        }
        if let sub = info.subtitle, !sub.isEmpty { return sub }
        return s.name
    }

    /// 副标签：有编号且有副标题时，在下面小字补上副标题
    private func seasonSubLabel(for s: OVideoItem) -> String? {
        guard let info = videoSeriesInfo(from: s.name),
              info.season != nil,
              let sub = info.subtitle, !sub.isEmpty else { return nil }
        return sub
    }

    private func seasonChip(for s: OVideoItem, isCurrent: Bool) -> some View {
        VStack(spacing: 5) {
            Group {
                if let name = s.image, !name.isEmpty, let url = OVideoAPI.coverURL(for: name) {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFill()
                        default:
                            ZStack {
                                Color.gray.opacity(0.12)
                                Image(systemName: "film").foregroundColor(.secondary.opacity(0.5))
                            }
                        }
                    }
                } else {
                    ZStack {
                        Color.gray.opacity(0.12)
                        Image(systemName: "film").foregroundColor(.secondary.opacity(0.5))
                    }
                }
            }
            .frame(width: 72, height: 100)
            .clipped()
            .cornerRadius(8)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isCurrent ? Color.accentColor : Color.white.opacity(0.15),
                            lineWidth: isCurrent ? 2 : 1)
            )
            .overlay(alignment: .bottomLeading) {
                if isCurrent {
                    Text(isGlobalEnglishMode ? "Now" : "当前")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor))
                        .padding(4)
                }
            }

            VStack(spacing: 2) {
                Text(seasonLabel(for: s))
                    .font(.system(size: 11, weight: isCurrent ? .bold : .medium))
                    .foregroundColor(isCurrent ? .accentColor : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let sub = seasonSubLabel(for: s) {
                    Text(sub)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary.opacity(0.75))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
        .frame(width: 72)
    }

    // MARK: - 导航栏标题
    private var navTitleView: some View {
        let hasInfo = (item.info != nil && !item.info!.isEmpty)
        let combined = hasInfo ? "\(item.name) · \(item.info!)" : item.name
        let isLong = combined.count > 14

        return Group {
            if hasInfo && isLong {
                VStack(spacing: 1) {
                    Text(item.name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(item.info!)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: 240)
            } else {
                Text(combined)
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
            }
        }
    }

    // MARK: - 1. 沉浸式模糊背景
    private var blurBackgroundSection: some View {
        GeometryReader { geo in
            Group {
                if let imageName = item.image, !imageName.isEmpty,
                   let url = OVideoAPI.coverURL(for: imageName) {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height * 0.5)
                                .clipped()
                                .blur(radius: 40)
                                .opacity(0.25)
                        default:
                            EmptyView()
                        }
                    }
                }
            }
            .ignoresSafeArea()
        }
    }
    
    // MARK: - 2. 头部海报与元数据
    private var headerSection: some View {
        HStack(alignment: .top, spacing: 18) {
            Group {
                if let imageName = item.image, !imageName.isEmpty,
                   let url = OVideoAPI.coverURL(for: imageName) {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFill()
                        default:
                            ZStack {
                                Color.gray.opacity(0.1)
                                Image(systemName: "film")
                                    .font(.largeTitle)
                                    .foregroundColor(.secondary.opacity(0.5))
                            }
                        }
                    }
                } else {
                    ZStack {
                        Color.gray.opacity(0.1)
                        Image(systemName: "film")
                            .font(.largeTitle)
                            .foregroundColor(.secondary.opacity(0.5))
                    }
                }
            }
            .frame(width: 125, height: 175)
            .clipped()
            .cornerRadius(12)
            .shadow(color: Color.black.opacity(0.3), radius: 8, x: 0, y: 4)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
            
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    if let alias = item.alias, !alias.isEmpty {
                        infoRow(label: isGlobalEnglishMode ? "Alias" : "又名", value: alias)
                    }
                    if let director = item.director, !director.isEmpty {
                        let directors = director.split(separator: "、")
                                                .map { $0.trimmingCharacters(in: .whitespaces) }
                                                .filter { !$0.isEmpty }
                        clickableNamesRow(label: isGlobalEnglishMode ? "Director" : "导演", names: directors)
                    }
                    if !item.starringCast.isEmpty {
                        clickableNamesRow(label: isGlobalEnglishMode ? "Starring" : "主演", names: item.starringCast)
                    }
                    if let types = item.types, !types.isEmpty {
                        infoRow(label: isGlobalEnglishMode ? "Genre" : "类型",
                                value: types.joined(separator: "、"))
                    }
                    if let region = item.region, !region.isEmpty {
                        infoRow(label: isGlobalEnglishMode ? "Region" : "地区", value: region)
                    }
                    if let date = item.date, !date.isEmpty {
                        infoRow(label: isGlobalEnglishMode ? "Release" : "上映", value: date)
                    }
                }
                
                if let ratings = item.ratings {
                    let validRatings = ratings.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
                    if !validRatings.isEmpty {
                        HStack(spacing: 8) {
                            ForEach(validRatings.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                                let color = ratingColor(for: key)
                                HStack(spacing: 4) {
                                    Text(key).font(.system(size: 9, weight: .medium))
                                    Text(value).font(.system(size: 11, weight: .bold))
                                }
                                .foregroundColor(color.opacity(0.85))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.06))
                                )
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }
    
    // MARK: - 3. 播放列表
    private var playlistSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Divider()
                .background(Color.secondary.opacity(0.1))
                .padding(.horizontal, 16)

            HStack(spacing: 8) {
                Text(isGlobalEnglishMode ? "Episodes" : "播放列表")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)

                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        showLineHint.toggle()
                    }
                    hasSeenPlaylistLineHint = true
                } label: {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundColor(.orange)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)

                Spacer()

                if !isLoadingPlaylist && !sortedPlaylist.isEmpty {
                    if isMultiEpisodeVideo {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isEpisodeAscending.toggle()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                // 图标取反：当前正序 → 显示向下箭头（切换到倒序）；当前倒序 → 向上箭头（切换到正序）
                                Image(systemName: isEpisodeAscending ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                                    .font(.system(size: 13))
                                // 文字取反
                                Text(isEpisodeAscending
                                    ? (isGlobalEnglishMode ? "Desc" : "倒序")
                                    : (isGlobalEnglishMode ? "Asc" : "正序"))
                                    .font(.system(size: 12, weight: .bold))
                            }
                            // ✅ 使用线路按钮一模一样样式：浅底色胶囊，accent文字，无渐变无阴影
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.12))
                            )
                        }
                    }

                    Button {
                        handleDownloadTapped()          // ⭐ 单集直接下载 / 多集弹界面
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.down.fill")
                                .font(.system(size: 13))
                            Text(isMultiEpisodeVideo
                                 ? (isGlobalEnglishMode ? "Batch" : "批量下载")
                                 : (isGlobalEnglishMode ? "Cache" : "下载"))
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule().fill(
                                LinearGradient(colors: [Color.orange, Color.pink],
                                            startPoint: .topLeading, endPoint: .bottomTrailing)
                            )
                        )
                        .shadow(color: Color.orange.opacity(0.35), radius: 4, x: 0, y: 2)
                    }
                }
            }
            .padding(.horizontal, 16)

            if showLineHint {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.orange)
                    Text(isGlobalEnglishMode
                         ? "Try switching lines to find the fastest video source."
                         : "尝试切换线路来匹配速度最快的视频源")
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation { showLineHint = false }
                        hasSeenPlaylistLineHint = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.orange.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                )
                .padding(.horizontal, 16)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if isLoadingPlaylist {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else if sortedPlaylist.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "hourglass.badge.plus")
                        .font(.system(size: 36))
                        .foregroundColor(.orange.opacity(0.8))
                        .padding(.top, 8)

                    Text(isGlobalEnglishMode ? "Video is being negotiated, please wait patiently..." : "视频正在洽谈接入中，请耐心等候...")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(
                    RoundedRectangle(cornerRadius: 16).fill(Color.secondary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16).stroke(Color.orange.opacity(0.15), lineWidth: 1)
                )
                .padding(.horizontal, 16)

            } else {
                FlowLayout(spacing: 8) {
                    ForEach(Array(sortedPlaylist.enumerated()), id: \.offset) { idx, ch in
                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                                selectedChannelIndex = idx
                            }
                            // 【需求3】此刻用户正准备播放，只累积分数，绝不打断
                            NotificationPermissionManager.shared.record(.videoLineSwitch)
                        } label: {
                            let displayName = isGlobalEnglishMode ? "Line \(idx + 1)" : "线路 \(idx + 1)"
                            Text(displayName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(selectedChannelIndex == idx ? .accentColor : .secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(selectedChannelIndex == idx
                                            ? Color.accentColor.opacity(0.12)
                                            : Color.secondary.opacity(0.05))
                                )
                                .overlay(
                                    Capsule()
                                        .stroke(selectedChannelIndex == idx ? Color.accentColor.opacity(0.3) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)

                if selectedChannelIndex < sortedPlaylist.count {
                    let channel = sortedPlaylist[selectedChannelIndex]
                    let sortedEps = channel.sortedEpisodes(ascending: isEpisodeAscending)
                    let cachedSet = cachedOriginalURLs          // ⭐ 只算一次
                    let subscribed = authManager.isSubscribed
                    let noQuota = quotaManager.remaining <= 0

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 10)], spacing: 10) {
                        ForEach(sortedEps, id: \.url) { episode in
                            Button {
                                selectedEpisode = episode
                                NotificationPermissionManager.shared.record(.videoEpisodeTap)
                                attemptPlay(episode: episode)
                            } label: {
                                ZStack(alignment: .topTrailing) {
                                    Text(episode.name)
                                        .font(.system(size: 12, weight: .bold))
                                        .minimumScaleFactor(0.75)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .foregroundColor(.white)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 46)
                                        .padding(.horizontal, 4)
                                        .background(
                                            LinearGradient(colors: [Color(.systemIndigo), Color(.systemPurple)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                                        )
                                        .cornerRadius(10)
                                        .shadow(color: Color(.systemPurple).opacity(0.35), radius: 5, x: 0, y: 2)
                                        .overlay(RoundedRectangle(cornerRadius: 10)
                                            .stroke(Color.white.opacity(0.25), lineWidth: 1))

                                    episodeBadge(url: episode.url, cachedSet: cachedSet,
                                                 subscribed: subscribed, noQuota: noQuota)
                                }
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                }
            }
        }
    }

    @ViewBuilder
    private func episodeBadge(url: String, cachedSet: Set<String>, subscribed: Bool, noQuota: Bool) -> some View {
        if cachedSet.contains(url) {
            badgeIcon("arrow.down.circle.fill", .blue)
        } else if !subscribed {
            if quotaManager.isUnlocked(url) { badgeIcon("checkmark.circle.fill", .green) }
            else if noQuota { badgeIcon("lock.fill", .orange) }
        }
    }

    private func badgeIcon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 8))
            .foregroundColor(.white)
            .padding(3)
            .background(Circle().fill(color))
            .offset(x: 3, y: -3)
    }

    private func attemptPlay(episode: (name: String, url: String)) {
        switch decideVideoAccess(episodeKey: episode.url, auth: authManager, quota: quotaManager) {
        case .allowed:
            chargeOnPlayURL = nil
            navigateToPlayer = true
        case .needLogin:
            showLoginAlert = true
        case .needConsume(let r):
            pendingEpisode = episode
            consumeRemaining = r
            showConsumeConfirm = true
        case .exhausted:
            NewsPointsCoordinator.shared.authRef = authManager
            NewsPointsCoordinator.shared.presentInsufficient(needLogin: false, context: .video)
        }
    }

    /// ⭐ 不再立即扣点：带着"待扣点"进入播放页，真正开始播放后才扣
    private func consumeAndPlay() async {
        guard let ep = pendingEpisode else { return }
        chargeOnPlayURL = ep.url
        selectedEpisode = ep
        navigateToPlayer = true
    }
    
    // MARK: - 4. 详情介绍块
    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !item.otherCast.isEmpty || (item.intro != nil && !item.intro!.isEmpty) {
                Divider()
                    .background(Color.secondary.opacity(0.1))
                    .padding(.horizontal, 16)
            }
            
            if !item.otherCast.isEmpty {
                clickableNamesBlock(
                    title: isGlobalEnglishMode ? "Other Cast" : "其他演员", 
                    names: item.otherCast
                )
            }
            
            if let intro = item.intro, !intro.isEmpty {
                sectionBlock(title: isGlobalEnglishMode ? "Synopsis" : "剧情简介", content: intro)
            }
        }
    }

    private func clickableNamesBlock(title: String, names: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.primary)
            
            FlowLayout(spacing: 6) {
                ForEach(names, id: \.self) { name in
                    let cleaned = cleanName(name)
                    Button {
                        searchKeyword = cleaned
                        navigateToSearch = true
                    } label: {
                        Text(cleaned)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.03))
        )
        .padding(.horizontal, 16)
    }

    // MARK: - 5. 辅助视图
    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("\(label):")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: isGlobalEnglishMode ? 55 : 50, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    
    private func sectionBlock(title: String, content: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.primary)
            
            Text(content)
                .font(.system(size: 13))
                .foregroundColor(.secondary)
                .lineSpacing(5)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.03))
        )
        .padding(.horizontal, 16)
    }
    
    private func ratingColor(for key: String) -> Color {
        let k = key.lowercased()
        if k.contains("豆瓣") { return .green }
        if k.contains("imdb") { return .orange }
        return .secondary
    }
    
    private func clickableNamesRow(label: String, names: [String]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("\(label):")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .frame(width: isGlobalEnglishMode ? 55 : 50, alignment: .leading)
            
            FlowLayout(spacing: 6) {
                ForEach(names, id: \.self) { name in
                    let cleaned = cleanName(name)
                    Button {
                        searchKeyword = cleaned
                        navigateToSearch = true
                    } label: {
                        Text(cleaned)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct BatchDownloadView: View {
    let item: OVideoItem
    let channel: OVideoChannel
    let channelDisplayName: String
    let isAscending: Bool
    let onStartDownloads: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var authManager: AuthManager
    @AppStorage("isGlobalEnglishMode") private var isGlobalEnglishMode = false
    private let downloadManager = HLSDownloadManager.shared
    @ObservedObject private var downloadIndex = HLSDownloadManager.shared.statusIndex
    @ObservedObject private var quotaManager = FreeQuotaManager.shared
    private let network = NetworkMonitor.shared
    @State private var processingTotal = 0
    @State private var showCellularAlert = false
    @State private var pendingCellularBatch: [(name: String, url: String)] = []

    @State private var selectedURLs: Set<String> = []
    @State private var isProcessing = false
    @State private var processedCount = 0
    @State private var showSubscriptionSheet = false
    @State private var showQuotaExhaustedAlert = false

    @State private var pendingBatch: [(name: String, url: String)] = []
    @State private var batchConsumeCount = 0
    @State private var showBatchConsumeConfirm = false
    @State private var chargeOnComplete = false

    private enum EpisodeStatus {
        case available
        case downloading
        case cached
    }

    private var episodes: [(name: String, url: String)] {
        channel.sortedEpisodes(ascending: isAscending)
    }

    private func expectedTitle(for ep: (name: String, url: String)) -> String {
        "\(item.name) · \(ep.name)"
    }

    private func status(for ep: (name: String, url: String)) -> EpisodeStatus {
        switch downloadIndex.statusByTitle[expectedTitle(for: ep)] {
        case .cached?:      return .cached
        case .downloading?: return .downloading
        case nil:           return .available
        }
    }

    private var selectableEpisodes: [(name: String, url: String)] {
        episodes.filter { status(for: $0) == .available }
    }

    private var allSelected: Bool {
        !selectableEpisodes.isEmpty && selectedURLs.count == selectableEpisodes.count
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(.systemGroupedBackground),
                             Color.accentColor.opacity(0.05)],
                    startPoint: .top, endPoint: .bottom
                ).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerCard
                        episodeGrid
                        Spacer(minLength: 120)
                    }
                    .padding(.top, 12)
                }

                VStack {
                    Spacer()
                    bottomBar
                }

                if isProcessing {
                    processingOverlay
                }
            }
            .navigationTitle(isGlobalEnglishMode ? "Batch Download" : "批量下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(isGlobalEnglishMode ? "Cancel" : "取消") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if allSelected {
                                selectedURLs.removeAll()
                            } else {
                                selectedURLs = Set(selectableEpisodes.map { $0.url })
                            }
                        }
                    } label: {
                        Text(allSelected
                             ? (isGlobalEnglishMode ? "Deselect All" : "取消全选")
                             : (isGlobalEnglishMode ? "Select All" : "全选"))
                            .font(.system(size: 14, weight: .medium))
                    }
                    .disabled(selectableEpisodes.isEmpty)
                }
            }
            .sheet(isPresented: $showSubscriptionSheet) {
                SubscriptionView()
            }
            // ⭐ 批量消耗确认（文案更清晰）
            .alert(isGlobalEnglishMode ? "Use Free Passes" : "使用免费点数",
                isPresented: $showBatchConsumeConfirm) {
                Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
                Button(isGlobalEnglishMode ? "Confirm" : "确认使用") {
                    Task { await confirmBatchDownload() }
                }
            } message: {
                Text((isGlobalEnglishMode
                    ? "This will use \(batchConsumeCount) passes (welcome passes used first).\n"
                    : "本次将消耗 \(batchConsumeCount) 点\n")
                    + quotaManager.remainingSummary(english: isGlobalEnglishMode)
                    + "\n" + VideoChargeService.downloadNote(english: isGlobalEnglishMode))
            }
            // ⭐ 额度不足提示
            .alert(isGlobalEnglishMode ? "Not Enough Passes" : "免费点数不足",
                isPresented: $showQuotaExhaustedAlert) {
                Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
                Button(isGlobalEnglishMode ? "Subscribe" : "订阅") {
                    showSubscriptionSheet = true
                }
            } message: {
                Text((isGlobalEnglishMode
                    ? "You need \(batchConsumeCount) passes. \(quotaManager.remainingSummary(english: true)). Subscribe for unlimited access."
                    : "本次操作需消耗 \(batchConsumeCount) 点，当前\(quotaManager.remainingSummary(english: false))。订阅后即可无限畅享所有视频。"))
            }
            .alert(isGlobalEnglishMode ? "Cellular Network Warning" : "蜂窝网络提示",
                isPresented: $showCellularAlert) {
                Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {
                    pendingCellularBatch = []
                }
                Button(isGlobalEnglishMode ? "Download Anyway" : "允许并下载") {
                    performDownloads(pendingCellularBatch)
                    pendingCellularBatch = []
                }
            } message: {
                Text(isGlobalEnglishMode
                    ? "You are on a cellular network. Downloading will use mobile data. Continue?"
                    : "当前处于蜂窝网络，批量下载将消耗流量，是否继续？")
            }
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            coverThumb
            VStack(alignment: .leading, spacing: 6) {
                Text(item.name)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Text(channelDisplayName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))

                let occupiedCount = episodes.count - selectableEpisodes.count
                if occupiedCount > 0 {
                    Text(isGlobalEnglishMode
                         ? "\(selectableEpisodes.count) selectable · \(occupiedCount) in cache/queue"
                         : "可下载 \(selectableEpisodes.count) 集 · \(occupiedCount) 集已在下载/队列")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                } else {
                    Text(isGlobalEnglishMode
                         ? "\(episodes.count) episodes available"
                         : "共 \(episodes.count) 集可下载")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .padding(.horizontal, 16)
    }

    private var coverThumb: some View {
        Group {
            if let name = item.image, !name.isEmpty,
               let url = OVideoAPI.coverURL(for: name) {
                CachedAsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let img): img.resizable().scaledToFill()
                    default: Rectangle().fill(Color.secondary.opacity(0.15))
                    }
                }
            } else {
                ZStack {
                    Rectangle().fill(Color.secondary.opacity(0.15))
                    Image(systemName: "film").foregroundColor(.secondary)
                }
            }
        }
        .frame(width: 56, height: 78)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var episodeGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 10)], spacing: 10) {
            ForEach(episodes, id: \.url) { ep in
                episodeCell(ep)
            }
        }
        .padding(.horizontal, 16)
    }

    private func episodeCell(_ ep: (name: String, url: String)) -> some View {
        let st = status(for: ep)
        let isOccupied = (st != .available)
        let isSelected = selectedURLs.contains(ep.url)

        return Button {
            guard !isOccupied else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                if isSelected { selectedURLs.remove(ep.url) }
                else { selectedURLs.insert(ep.url) }
            }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    switch st {
                    case .cached:
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    case .downloading:
                        Image(systemName: "arrow.down.circle.fill").foregroundColor(.orange)
                    case .available:
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(isSelected ? .accentColor : .secondary.opacity(0.5))
                    }
                }
                .font(.system(size: 18))

                VStack(alignment: .leading, spacing: 4) {
                    Text(ep.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(isOccupied ? .secondary : .primary)
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    if st != .available {
                        HStack {
                            Spacer(minLength: 0)
                            if st == .cached {
                                Text(isGlobalEnglishMode ? "Cached" : "已下载")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(.green)
                            } else if st == .downloading {
                                Text(isGlobalEnglishMode ? "In queue" : "队列中")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(.orange)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10)
                                    : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isSelected ? Color.accentColor.opacity(0.5)
                                    : Color.secondary.opacity(0.12),
                            lineWidth: 1)
            )
            .opacity(isOccupied ? 0.5 : 1.0)
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isOccupied)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(isGlobalEnglishMode ? "Selected" : "已选择")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text("\(selectedURLs.count)")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundColor(.accentColor)
            }
            Spacer()
            Button {
                startBatchDownload()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text(isGlobalEnglishMode ? "Download Selected" : "下载所选")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 24).padding(.vertical, 14)
                .background(
                    Capsule().fill(LinearGradient(
                        colors: selectedURLs.isEmpty
                            ? [Color.secondary.opacity(0.4), Color.secondary.opacity(0.4)]
                            : [Color.accentColor, Color.accentColor.opacity(0.8)],
                        startPoint: .leading, endPoint: .trailing))
                )
                .shadow(color: Color.accentColor.opacity(selectedURLs.isEmpty ? 0 : 0.3),
                        radius: 8, y: 3)
            }
            .disabled(selectedURLs.isEmpty || isProcessing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            .ultraThinMaterial,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private var processingOverlay: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView().tint(.white).scaleEffect(1.3)
                Text(isGlobalEnglishMode
                     ? "Preparing downloads... \(processedCount)/\(processingTotal)"
                     : "正在准备下载… \(processedCount)/\(processingTotal)")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white)
            }
            .padding(28)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.55))
            )
        }
    }

    private func startBatchDownload() {
        chargeOnComplete = false
        let selected = episodes.filter {
            selectedURLs.contains($0.url) && status(for: $0) == .available
        }
        guard !selected.isEmpty else { return }

        if authManager.isSubscribed {
            performDownloadsWithNetworkCheck(selected)
            return
        }

        let newOnes = selected.filter { !quotaManager.isUnlocked($0.url) }
        if newOnes.isEmpty {
            performDownloadsWithNetworkCheck(selected)
            return
        }

        batchConsumeCount = newOnes.count

        if quotaManager.remaining - downloadManager.pendingChargeCount < newOnes.count {
            showQuotaExhaustedAlert = true
            return
        }

        pendingBatch = selected
        showBatchConsumeConfirm = true
    }

    /// ⭐ 不再立即扣点：每集下载成功后才各扣 1 点
    private func confirmBatchDownload() async {
        let selected = pendingBatch
        guard !selected.isEmpty else { return }
        showBatchConsumeConfirm = false
        pendingBatch = []
        chargeOnComplete = true
        performDownloadsWithNetworkCheck(selected)
    }

    private func performDownloads(_ selected: [(name: String, url: String)]) {
        guard !selected.isEmpty else { return }
        isProcessing = true
        processedCount = 0
        processingTotal = selected.count
        let eps = selected
        let chargeKeys: Set<String> = (chargeOnComplete && !authManager.isSubscribed)
            ? Set(eps.map { $0.url }.filter { !quotaManager.isUnlocked($0) }) : []

        Task { @MainActor in
            // ⭐ 最多 4 路并发解析真实地址；入队仍按用户选择顺序
            var resolved = [String?](repeating: nil, count: eps.count)
            await withTaskGroup(of: (Int, String?).self) { group in
                var next = 0
                let limit = min(4, eps.count)
                while next < limit {
                    let i = next, url = eps[i].url
                    group.addTask { (i, try? await OVideoAPI.resolveRealURL(episodeURL: url)) }
                    next += 1
                }
                for await (i, real) in group {
                    resolved[i] = real
                    processedCount += 1
                    if next < eps.count {
                        let j = next, url = eps[j].url
                        group.addTask { (j, try? await OVideoAPI.resolveRealURL(episodeURL: url)) }
                        next += 1
                    }
                }
            }
            for (i, ep) in eps.enumerated() {
                guard let real = resolved[i] else { continue }
                downloadManager.startDownload(urlString: real,
                                              title: "\(item.name) · \(ep.name)",
                                              coverImage: item.image,
                                              seriesTitle: item.name,
                                              episodeName: ep.name,
                                              episodeKey: ep.url,
                                              sourceURL: item.url,
                                              chargeEpisodeKey: chargeKeys.contains(ep.url) ? ep.url : nil)
            }
            isProcessing = false
            dismiss()
            onStartDownloads()
        }
    }
    
    private func performDownloadsWithNetworkCheck(_ selected: [(name: String, url: String)]) {
        if !network.isWiFi {
            pendingCellularBatch = selected
            showCellularAlert = true
        } else {
            performDownloads(selected)
        }
    }
}