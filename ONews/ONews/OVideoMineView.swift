// /Users/yanzhang/Coding/Xcode/ONews/ONews/OVideoMineView.swift
// 「我的」：下载 / 收藏 / 观看记录 三栏 + 收藏数据管理 + 收藏成功动画（HUD）+ 首次提示气泡

import SwiftUI
import UIKit

// MARK: - 首次提示 / 触感
enum FavoriteTip {
    static let seenKey = "OVideo_HasSeenFavoriteTip"
    static func text(_ en: Bool) -> String {
        en ? "Find it anytime in Me → Favorites" : "可以去「我的 → 收藏」查看"
    }
}

enum OVideoHaptics {
    @MainActor static func favorite(_ added: Bool) {
        if added { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        else { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }
}

// MARK: - 收藏数据
struct VideoFavoriteRecord: Codable, Identifiable, Hashable {
    var id: String { item.url }
    var item: OVideoItem
    let addedAt: Date
}

extension OVideoItem {
    /// 收藏只存展示所需字段，丢掉体积较大的 playlist
    var favoriteSnapshot: OVideoItem {
        OVideoItem(time: time, name: name, url: url, info: info, image: image,
                   director: director, writers: writers, cast: cast, types: types,
                   region: region, date: date, alias: alias, intro: intro,
                   ratings: ratings, playlist: nil, update: update)
    }
}

@MainActor
final class VideoFavoriteManager: ObservableObject {
    static let shared = VideoFavoriteManager()

    @Published private(set) var records: [VideoFavoriteRecord] = []
    private var urlSet = Set<String>()
    private let storageKey = "ONews_VideoFavorites"
    private let maxCount = 500

    private init() { load() }

    func isFavorite(_ url: String) -> Bool { urlSet.contains(url) }

    /// 返回 true = 现在是已收藏
    @discardableResult
    func toggle(_ item: OVideoItem) -> Bool {
        if isFavorite(item.url) { remove(url: item.url); return false }
        add(item); return true
    }

    func add(_ item: OVideoItem) {
        guard !item.url.isEmpty else { return }
        records.removeAll { $0.item.url == item.url }
        records.insert(VideoFavoriteRecord(item: item.favoriteSnapshot, addedAt: Date()), at: 0)
        if records.count > maxCount { records = Array(records.prefix(maxCount)) }
        rebuildSet(); save()
    }

    func remove(url: String) {
        guard urlSet.contains(url) else { return }
        records.removeAll { $0.item.url == url }
        rebuildSet(); save()
    }

    /// 进入详情页时用最新数据刷新快照（更新集数 / 评分等），内容没变不写盘
    func refreshSnapshot(_ item: OVideoItem) {
        guard let i = records.firstIndex(where: { $0.item.url == item.url }) else { return }
        let snap = item.favoriteSnapshot
        guard !records[i].item.hasSameContent(as: snap) else { return }
        records[i].item = snap
        save()
    }

    private func rebuildSet() { urlSet = Set(records.map { $0.item.url }) }

    private func save() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([VideoFavoriteRecord].self, from: data) else { return }
        records = decoded
        rebuildSet()
    }
}

// MARK: - ⭐ 收藏成功 HUD（独立 UIWindow：任何页面、任何导航层级都能显示，且完全不拦截触摸）
@MainActor
final class OVideoHUD {
    static let shared = OVideoHUD()
    private var window: UIWindow?
    private var host: UIHostingController<AnyView>?
    private var token = 0
    private init() {}

    func showFavorite(added: Bool, tip: String? = nil) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }

        if window == nil || window?.windowScene !== scene {
            let w = UIWindow(windowScene: scene)
            w.windowLevel = .alert + 1
            w.backgroundColor = .clear
            w.isUserInteractionEnabled = false
            let h = UIHostingController(rootView: AnyView(EmptyView()))
            h.view.backgroundColor = .clear
            w.rootViewController = h
            window = w
            host = h
        }

        token += 1
        let my = token
        host?.rootView = AnyView(FavoriteHUDView(added: added, tip: tip).id(my))
        window?.layer.removeAllAnimations()
        window?.alpha = 1
        window?.isHidden = false

        let delay: Double = tip == nil ? 1.2 : 2.6
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self = self, self.token == my, let w = self.window else { return }
            UIView.animate(withDuration: 0.25, animations: { w.alpha = 0 }) { finished in
                if finished { w.isHidden = true }
            }
        }
    }
}

struct FavoriteHUDView: View {
    let added: Bool
    let tip: String?
    @AppStorage("isGlobalEnglishMode") private var en = false
    @State private var appear = false
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                if added {
                    Circle()
                        .stroke(Color.orange.opacity(0.6), lineWidth: 2)
                        .frame(width: 52, height: 52)
                        .scaleEffect(pulse ? 1.7 : 0.6)
                        .opacity(pulse ? 0 : 0.9)
                }
                Image(systemName: added ? "heart.fill" : "heart.slash.fill")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(added ? Color.orange : Color.secondary)
                    .scaleEffect(appear ? 1 : 0.2)
            }
            .frame(width: 64, height: 64)

            Text(added ? (en ? "Added to Favorites" : "已收藏")
                       : (en ? "Removed from Favorites" : "已取消收藏"))
                .font(.system(size: 15, weight: .semibold))

            if let tip = tip {
                Text(tip)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 200)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .scaleEffect(appear ? 1 : 0.85)
        .opacity(appear ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.spring(response: 0.38, dampingFraction: 0.55)) { appear = true }
            withAnimation(.easeOut(duration: 0.7)) { pulse = true }
        }
    }
}

// MARK: - 首次使用悬浮提示气泡（详情页右上角爱心下方）
struct FavoriteTipBubble: View {
    let text: String
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            BubbleArrow()
                .fill(Color.orange)
                .frame(width: 16, height: 8)
                .padding(.trailing, 14)
            HStack(spacing: 8) {
                Image(systemName: "heart.text.square.fill").font(.system(size: 15))
                Text(text)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).opacity(0.85)
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange))
            .shadow(color: Color.orange.opacity(0.35), radius: 8, y: 3)
        }
        .frame(maxWidth: 260, alignment: .trailing)
        .contentShape(Rectangle())
        .onTapGesture(perform: onClose)
    }
}

private struct BubbleArrow: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - 「我的」三栏
enum MyVideoTab: Int, CaseIterable, Hashable {
    case downloads, favorites, history

    func title(_ en: Bool) -> String {
        switch self {
        case .downloads: return en ? "Downloads" : "下载"
        case .favorites: return en ? "Favorites" : "收藏"
        case .history:   return en ? "History" : "观看记录"
        }
    }
    var icon: String {
        switch self {
        case .downloads: return "arrow.down.circle.fill"
        case .favorites: return "heart.fill"
        case .history:   return "clock.arrow.circlepath"
        }
    }
    var color: Color {
        switch self {
        case .downloads: return .blue
        case .favorites: return .orange
        case .history:   return .purple
        }
    }
}

struct MyVideoHubView: View {
    @ObservedObject private var index = HLSDownloadManager.shared.statusIndex
    @ObservedObject private var favorites = VideoFavoriteManager.shared
    @ObservedObject private var history = VideoPlayRecordManager.shared
    @AppStorage("isGlobalEnglishMode") private var isGlobalEnglishMode = false

    @State private var selected: MyVideoTab
    @State private var scrolled: MyVideoTab?
    @State private var didAlign = false
    @State private var showClearHistory = false
    @Namespace private var ns

    /// initialTab 为 nil 时按「有内容优先：下载 → 收藏 → 观看」自动选择
    init(initialTab: MyVideoTab? = nil) {
        let t = initialTab ?? MyVideoHubView.preferredTab()
        _selected = State(initialValue: t)
        _scrolled = State(initialValue: t)
    }

    static func preferredTab() -> MyVideoTab {
        MainActor.assumeIsolated {
            let idx = HLSDownloadManager.shared.statusIndex
            if idx.cachedCount > 0 || idx.downloadingCount > 0 { return .downloads }
            if !VideoFavoriteManager.shared.records.isEmpty { return .favorites }
            if !VideoPlayRecordManager.shared.records.isEmpty { return .history }
            return .downloads
        }
    }

    private func count(_ t: MyVideoTab) -> Int {
        switch t {
        case .downloads: return index.cachedCount + index.downloadingCount
        case .favorites: return favorites.records.count
        case .history:   return history.records.count
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabHeader
            Divider().opacity(0.4)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    // ⚠️ 刻意用非 Lazy 的 HStack：子页面内的 navigationDestination 不能放在 Lazy 容器里
                    HStack(spacing: 0) {
                        VideoCacheView(embedded: true)
                            .containerRelativeFrame(.horizontal)
                            .id(MyVideoTab.downloads)
                        VideoFavoritesView()
                            .containerRelativeFrame(.horizontal)
                            .id(MyVideoTab.favorites)
                        VideoPlayHistoryView(embedded: true)
                            .containerRelativeFrame(.horizontal)
                            .id(MyVideoTab.history)
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $scrolled)
                .onAppear {
                    guard !didAlign else { return }
                    didAlign = true
                    let t = selected
                    DispatchQueue.main.async {
                        var tr = Transaction()
                        tr.disablesAnimations = true
                        withTransaction(tr) { proxy.scrollTo(t, anchor: .leading) }
                    }
                }
            }
        }
        .background(Color(UIColor.systemGroupedBackground))
        .navigationTitle(isGlobalEnglishMode ? "Me" : "我的")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if selected == .history && !history.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isGlobalEnglishMode ? "Clear" : "清空") { showClearHistory = true }
                        .foregroundColor(.red)
                }
            }
        }
        .confirmationDialog(isGlobalEnglishMode ? "Clear all watch history?" : "确定清空全部观看记录？",
                            isPresented: $showClearHistory, titleVisibility: .visible) {
            Button(isGlobalEnglishMode ? "Clear All" : "清空", role: .destructive) {
                withAnimation { history.clearAll() }
            }
            Button(isGlobalEnglishMode ? "Cancel" : "取消", role: .cancel) {}
        }
        .onChange(of: scrolled) { _, t in
            guard let t = t, t != selected else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selected = t }
        }
    }

    private func select(_ t: MyVideoTab) {
        guard t != selected else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            selected = t
            scrolled = t
        }
    }

    private var tabHeader: some View {
        HStack(spacing: 0) {
            ForEach(MyVideoTab.allCases, id: \.self) { tab in
                let isSel = tab == selected
                let c = count(tab)
                Button { select(tab) } label: {
                    VStack(spacing: 6) {
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(isSel ? tab.color : .secondary)
                            Text(tab.title(isGlobalEnglishMode))
                                .font(.system(size: isSel ? 16 : 15, weight: isSel ? .bold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            if c > 0 {
                                Text(c > 99 ? "99+" : "\(c)")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(isSel ? tab.color : Color.secondary.opacity(0.5)))
                            }
                        }
                        .foregroundColor(isSel ? .primary : .secondary)

                        ZStack {
                            if isSel {
                                Capsule().fill(tab.color)
                                    .matchedGeometryEffect(id: "mine_tab_underline", in: ns)
                                    .frame(width: 28, height: 3)
                            } else {
                                Capsule().fill(Color.clear).frame(width: 28, height: 3)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial)
    }
}

// MARK: - 收藏列表
struct VideoFavoritesView: View {
    @EnvironmentObject private var dataManager: OVideoDataManager
    @ObservedObject private var favorites = VideoFavoriteManager.shared
    @AppStorage("isGlobalEnglishMode") private var isGlobalEnglishMode = false
    /// ⭐ 用 item 驱动跳转（不绑在行上），在详情页取消收藏时不会被意外 pop 回来
    @State private var openItem: OVideoItem? = nil

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(.systemGroupedBackground), Color.orange.opacity(0.04)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()

            if favorites.records.isEmpty {
                emptyState
            } else {
                List {
                    Section(header: header) {
                        ForEach(favorites.records) { rec in
                            Button { openItem = rec.item } label: {
                                FavoriteItemCard(record: rec)
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    withAnimation { favorites.remove(url: rec.item.url) }
                                } label: {
                                    Label(isGlobalEnglishMode ? "Remove" : "取消收藏",
                                          systemImage: "heart.slash")
                                }.tint(.red)
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    withAnimation { favorites.remove(url: rec.item.url) }
                                } label: {
                                    Label(isGlobalEnglishMode ? "Remove from Favorites" : "取消收藏",
                                          systemImage: "heart.slash")
                                }
                            }
                        }
                    }
                }
                .listStyle(PlainListStyle())
                .background(Color.clear)
            }
        }
        .navigationDestination(item: $openItem) { item in
            VideoDetailView(item: item, dataManager: dataManager, playSource: "favorite")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "heart.fill").foregroundColor(.orange)
            Text(isGlobalEnglishMode ? "Favorites" : "我的收藏")
                .font(.system(size: 16, weight: .bold))
            Text("\(favorites.records.count)")
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundColor(.white)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Capsule().fill(Color.orange))
            Spacer()
            Text(isGlobalEnglishMode ? "Swipe left to remove" : "左滑可取消收藏")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .textCase(nil)
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(Color.orange.opacity(0.10)).frame(width: 120, height: 120)
                Image(systemName: "heart")
                    .font(.system(size: 50, weight: .light)).foregroundColor(.orange)
            }
            Text(isGlobalEnglishMode ? "No favorites yet" : "还没有收藏")
                .font(.system(size: 16, weight: .semibold)).foregroundColor(.primary)
            Text(isGlobalEnglishMode
                 ? "Tap 🧡 on a detail page, or long-press a video card to add it."
                 : "在详情页点右上角 🧡，或在列表里长按视频卡片即可收藏")
                .font(.system(size: 13)).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FavoriteItemCard: View {
    let record: VideoFavoriteRecord
    @AppStorage("isGlobalEnglishMode") private var isGlobalEnglishMode = false

    private static let df: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .none
        f.doesRelativeDateFormatting = true; return f
    }()

    private func metaLine(_ it: OVideoItem) -> String {
        var parts: [String] = []
        if let d = it.date, !d.isEmpty { parts.append(d.split(separator: "(").first.map(String.init) ?? d) }
        if let r = it.region, !r.isEmpty { parts.append(r) }
        if let t = it.types, !t.isEmpty { parts.append(t.prefix(2).joined(separator: "/")) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let item = record.item
        let rating = item.bestRating
        let meta = metaLine(item)

        HStack(spacing: 12) {
            cover(item.image)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.primary).lineLimit(2)
                if let info = item.info, !info.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.up.fill")
                        Text(info).lineLimit(1)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.accentColor)
                }
                if !meta.isEmpty {
                    Text(meta).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                }
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill").foregroundColor(.orange)
                    Text((isGlobalEnglishMode ? "Added " : "收藏于 ") + Self.df.string(from: record.addedAt))
                        .foregroundColor(.secondary)
                }
                .font(.system(size: 11))
            }
            Spacer(minLength: 0)
            if rating > 0 {
                Text(String(format: "%.1f", rating))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.9)))
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.secondary.opacity(0.6))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(UIColor.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(Color.primary.opacity(0.06), lineWidth: 1))
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func cover(_ name: String?) -> some View {
        if let name = name, !name.isEmpty, let u = OVideoAPI.coverURL(for: name) {
            CachedAsyncImage(url: u) { phase in
                switch phase {
                case .success(let img): img.resizable().scaledToFill()
                default: Rectangle().fill(Color.secondary.opacity(0.15))
                }
            }
            .frame(width: 60, height: 84).clipped()
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.15))
                Image(systemName: "film").foregroundColor(.orange)
            }
            .frame(width: 60, height: 84)
        }
    }
}
