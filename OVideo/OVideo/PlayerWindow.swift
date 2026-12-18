import SwiftUI
import AVKit
import AVFoundation
import Combine
import AppKit

// MARK: - Payload
struct PlayPayload: Codable, Hashable, Identifiable {
    var id: String { episodeKey }
    var seriesTitle: String
    var episodeName: String
    var episodeKey: String
    var sourceURL: String?
    var cover: String?
    var channelName: String?
    var episodes: [EpisodeItem]
    var playSource: String?
}

enum SpeedStore {
    private static let key = "GW_PlaybackRate"
    static var rate: Float {
        get { let v = UserDefaults.standard.float(forKey: key); return (v > 0 && v <= 3) ? v : 1 }
        set { UserDefaults.standard.set(min(max(newValue, 0.5), 3), forKey: key) }
    }
}

enum VolumeStore {
    private static let key = "GW_PlayerVolume"
    static var value: Float {
        get {
            guard UserDefaults.standard.object(forKey: key) != nil else { return 1 }
            return min(max(UserDefaults.standard.float(forKey: key), 0), 1)
        }
        set { UserDefaults.standard.set(min(max(newValue, 0), 1), forKey: key) }
    }
}

enum PositionStore {
    private static func k(_ s: String) -> String { "GW_Pos_" + s }
    static func save(_ sec: Double, _ key: String) {
        guard sec > 5, !key.isEmpty else { return }
        UserDefaults.standard.set(sec, forKey: k(key))
    }
    static func load(_ key: String) -> Double { UserDefaults.standard.double(forKey: k(key)) }
    static func clear(_ key: String) { UserDefaults.standard.removeObject(forKey: k(key)) }
}

/// 秒 → 0:00 / 1:02:03
func gwTimeString(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "--:--" }
    let total = Int(t.rounded())
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

// MARK: - 视频渲染层（消除 AVPictureInPicturePlayerLayerView 层级冲突警告）
final class PlayerSurfaceView: NSView {
    override func makeBackingLayer() -> CALayer {
        let l = AVPlayerLayer()
        l.videoGravity = .resizeAspect
        l.backgroundColor = NSColor.black.cgColor
        return l
    }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    let onReady: (PlayerSurfaceView) -> Void

    func makeNSView(context: Context) -> PlayerSurfaceView {
        let v = PlayerSurfaceView()
        v.playerLayer.player = player
        let cb = onReady
        DispatchQueue.main.async { cb(v) }
        return v
    }
    func updateNSView(_ v: PlayerSurfaceView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

/// 拿到承载视图所在的 NSWindow（用于全屏切换）
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        let cb = onWindow
        DispatchQueue.main.async { cb(v.window) }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        let cb = onWindow
        DispatchQueue.main.async { cb(v.window) }
    }
}

// MARK: - 播放模型
@MainActor
final class PlayerModel: ObservableObject {

    enum Phase: Equatable {
        case idle, loading, playing, buffering, paused, failed
    }

    let player = AVPlayer()

    // MARK: 对外状态
    @Published var phase: Phase = .idle
    @Published var loading = true
    @Published var error: String?
    @Published var current: EpisodeItem?
    @Published var isLocal = false

    @Published var isPlaying = false
    @Published var intendsToPlay = false
    @Published var isBuffering = false
    @Published var showBusySpinner = false
    @Published var slowNetwork = false
    @Published var offerManualRetry = false
    @Published var busyOverlayDismissed = false

    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var bufferedTime: Double = 0
    @Published var isScrubbing = false
    @Published var scrubTime: Double = 0

    @Published var rate: Float = SpeedStore.rate
    @Published var volume: Float = VolumeStore.value
    @Published var isMuted = false
    @Published var isPiPActive = false
    @Published var pipReady = false

    var payload: PlayPayload?
    var onEnded: (() -> Void)?

    // MARK: 私有
    private var timeObs: Any?
    private var endObs: NSObjectProtocol?
    private var stallObs: NSObjectProtocol?
    private var failEndObs: NSObjectProtocol?
    private var statusObs: NSKeyValueObservation?
    private var tcsObs: NSKeyValueObservation?
    private var waitReasonObs: NSKeyValueObservation?
    private var bufferEmptyObs: NSKeyValueObservation?
    private var keepUpObs: NSKeyValueObservation?
    private var pip: AVPictureInPictureController?
    private var sleepToken: NSObjectProtocol?
    private var episodeKey = ""
    private var lastSavedAt: Double = -100
    private var loadGeneration = 0
    private var itemGeneration = 0
    private var didHandleReady = false

    private var wantsPlayback = false
    private var pendingStart: Double?

    // ⭐ 追逐式 seek（Apple QA1820）：同一时刻只有一个 seek 在跑，跑完再追最新目标
    private var isSeekInProgress = false
    private var chaseTarget: Double?
    private var chaseTolerance: CMTime = .zero
    private var seekTarget: Double?
    private var lastKickAt = Date.distantPast

    // 卡顿看门狗
    private var watchdog: Task<Void, Never>?
    private var loadWatch: Task<Void, Never>?
    private var recoveryAttempts = 0
    private var lastRecoveryAt = Date.distantPast
    private var isRecovering = false

    private let spinnerDelay: UInt64        = 350_000_000
    private let slowHintDelay: UInt64       = 5_650_000_000
    private let autoRecoverDelay: UInt64    = 9_000_000_000
    private let manualRetryDelay: UInt64    = 10_000_000_000
    private let loadTimeout: UInt64         = 20_000_000_000

    /// 本地包精确 seek（解码在本机，代价很小）；在线放宽一点，减少等待
    private var commitTolerance: CMTime {
        CMTime(seconds: isLocal ? 0.25 : 1.0, preferredTimescale: 600)
    }

    /// UI 用的"当前时间"：拖动中显示拖动位置；seek 进行中显示目标位置（连按快捷键可正确累加）
    var displayTime: Double { isScrubbing ? scrubTime : (seekTarget ?? currentTime) }

    init() {
        player.volume = VolumeStore.value
        player.actionAtItemEnd = .pause
        observeTimeControlStatus()
    }

    private static func isCancellation(_ e: Error) -> Bool {
        if e is CancellationError { return true }
        let ns = e as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    // MARK: - 载入
    func load(payload p: PlayPayload,
              episode: EpisodeItem,
              startAt: Double? = nil,
              resetRecovery: Bool = true,
              record: Bool = true,
              inPlace: Bool = false) async {

        loadGeneration += 1
        let gen = loadGeneration

        if !inPlace {
            payload = p; current = episode
            episodeKey = episode.url
            teardownItemObservers()
            stopWatchdog()
            resetSeekState()
            player.pause()
            wantsPlayback = false
            loading = true; error = nil
            busyOverlayDismissed = false
            currentTime = 0; duration = 0; bufferedTime = 0
            isScrubbing = false; lastSavedAt = -100
            pendingStart = startAt
            if resetRecovery { recoveryAttempts = 0 }
            recomputePhase()
            startLoadWatch(gen)
        }

        let target: URL
        let local: Bool
        if let u = await HLSDownloadManager.shared.localPlaybackURL(forEpisodeKey: episode.url) {
            guard gen == loadGeneration else { return }
            target = u; local = true
        } else {
            do {
                let real = try await VideoAPI.resolveRealURL(episodeURL: episode.url)
                guard gen == loadGeneration else { return }
                guard let u = URL(string: real) else {
                    if !inPlace { fail(with: T("无法播放", "Unable to play")) }
                    return
                }
                target = u; local = false
            } catch {
                guard gen == loadGeneration else { return }
                if inPlace { return }
                if Self.isCancellation(error) { return }
                fail(with: error.localizedDescription)
                return
            }
        }

        if inPlace {
            payload = p; current = episode
            episodeKey = episode.url
            teardownItemObservers()
            stopWatchdog()
            wantsPlayback = false
            loading = true; error = nil
            isScrubbing = false
            pendingStart = startAt
            recomputePhase()
            startLoadWatch(gen)
        }

        attachItem(url: target, local: local, payload: p, episode: episode, record: record)
    }

    private func attachItem(url: URL, local: Bool, payload p: PlayPayload,
                            episode: EpisodeItem, record: Bool) {
        isLocal = local
        itemGeneration += 1
        let ig = itemGeneration
        let key = episode.url
        didHandleReady = false
        resetSeekState()

        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        // ⭐ 本地：前向缓冲放大（回环服务器毫秒级回填），向前跳基本都落在缓冲区内
        item.preferredForwardBufferDuration = local ? 30 : 10
        // ⭐ 关键修复：本地也必须为 true。为 false 时 seek 出缓冲区后 AVPlayer 会把 rate 置 0 且不会自动恢复，
        //   这就是"快退几次就卡住、要等很久才恢复"的根因。起播 / 恢复改用 playImmediately 跳过等待
        player.automaticallyWaitsToMinimizeStalling = true
        player.replaceCurrentItem(with: item)

        statusObs = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            guard let self else { return }
            let status = observed.status
            let errText = observed.error?.localizedDescription
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                self.handleStatus(status, errorText: errText, episodeKey: key)
            }
        }

        bufferEmptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                self.recomputePhase()
            }
        }
        keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observed, _ in
            guard let self else { return }
            let likely = observed.isPlaybackLikelyToKeepUp
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                self.recomputePhase()
                if likely { self.kickIfStalled() }      // ⭐ 数据够了就立刻续播，不等看门狗
            }
        }

        timeObs = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] t in
                guard let self else { return }
                let sec = t.seconds
                Task { @MainActor in
                    guard ig == self.itemGeneration else { return }
                    self.tick(sec)
                }
            }

        endObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                       object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                PositionStore.clear(key)
                self.wantsPlayback = false
                self.recomputePhase()
                self.onEnded?()
            }
        }

        stallObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled,
                                                         object: item, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                self.recomputePhase()
                self.kickIfStalled()
            }
        }

        failEndObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                           object: item, queue: .main) { [weak self] note in
            guard let self else { return }
            let msg = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                if self.recoveryAttempts < 2 {
                    await self.recoverNow(hard: true)
                } else {
                    self.fail(with: msg ?? T("播放中断", "Playback interrupted"))
                }
            }
        }
        if record { recordPlayback(p, episode) }
    }

    private func handleStatus(_ status: AVPlayerItem.Status, errorText: String?, episodeKey: String) {
        switch status {
        case .readyToPlay:
            guard !didHandleReady else { recomputePhase(); return }   // 同一 item 只起播一次
            didHandleReady = true
            loading = false
            if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }

            let saved = PositionStore.load(episodeKey)
            var startAt = pendingStart ?? (saved > 5 ? saved : 0)
            pendingStart = nil
            if duration > 0, startAt > duration - 10 { startAt = 0 }
            if startAt > 1 {
                currentTime = startAt
                requestSeek(to: startAt, tolerance: commitTolerance, savePosition: false)
            }
            resumePlayback()
        case .failed:
            // ⭐ 先自动重建一次（本地：服务器端口可能已变；在线：地址可能过期），再失败才报错
            if recoveryAttempts < 1, let p = payload, let ep = current {
                recoveryAttempts += 1
                lastRecoveryAt = Date()
                let at = displayTime
                Task { await self.load(payload: p, episode: ep, startAt: at > 1 ? at : nil,
                                       resetRecovery: false, record: false) }
            } else {
                fail(with: errorText ?? T("播放失败", "Playback failed"))
            }
        default:
            recomputePhase()
        }
    }

    private func fail(with msg: String) {
        loading = false
        error = msg
        wantsPlayback = false
        player.pause()
        cancelLoadWatch()
        stopWatchdog()
        recomputePhase()
    }

    func dismissError() {
        guard error != nil else { return }
        error = nil
        loading = false
        if player.currentItem?.status == .readyToPlay {
            resumePlayback()
        } else {
            recomputePhase()
        }
    }

    func dismissBusyOverlay() {
        busyOverlayDismissed = true
    }

    private func tick(_ sec: Double) {
        guard sec.isFinite else { return }
        // ⭐ seek 进行中不要用播放器的旧时间覆盖目标，否则连按快捷键基准会乱
        if !isScrubbing, !isSeekInProgress, abs(sec - currentTime) > 0.01 { currentTime = sec }
        if let item = player.currentItem {
            let d = item.duration.seconds
            if d.isFinite, d > 0, abs(d - duration) > 0.5 { duration = d }
            // ⭐ 只显示「包含当前位置」的那段缓冲
            var buf = 0.0
            for v in item.loadedTimeRanges {
                let r = v.timeRangeValue
                let s = r.start.seconds, e = CMTimeRangeGetEnd(r).seconds
                guard s.isFinite, e.isFinite else { continue }
                if sec >= s - 1, sec <= e + 1 { buf = e; break }
            }
            if abs(buf - bufferedTime) > 0.2 { bufferedTime = buf }
        }
        if !isSeekInProgress, abs(sec - lastSavedAt) >= 5 {
            lastSavedAt = sec
            PositionStore.save(sec, episodeKey)
        }
        if let p = pip {
            let active = p.isPictureInPictureActive
            if active != isPiPActive { isPiPActive = active }
        }
        if phase == .playing, recoveryAttempts > 0,
           Date().timeIntervalSince(lastRecoveryAt) > 20 {
            recoveryAttempts = 0
        }
    }

    private func recordPlayback(_ p: PlayPayload, _ ep: EpisodeItem) {
        let ident = AuthManager.shared.trackIdentity
        TrackingManager.shared.track(.play, userId: ident.id, userType: ident.type,
                                     videoURL: ep.url,
                                     videoTitle: "\(p.seriesTitle) · \(ep.name)",
                                     source: p.playSource)
        PlayRecordStore.shared.add(title: p.seriesTitle, episode: ep.name, url: ep.url,
                                   cover: p.cover, channel: p.channelName, source: p.sourceURL)
        SeriesTrackManager.shared.recordWatch(sourceURL: p.sourceURL, title: p.seriesTitle,
                                             cover: p.cover, episodeName: ep.name,
                                             channelName: p.channelName)
    }

    // MARK: - 播放控制
    func togglePlay() {
        if wantsPlayback { pausePlayback() } else { resumePlayback() }
    }

    /// 本地：立即按目标倍速播放（不等缓冲判定）；在线：设 rate，交给 AVPlayer 防卡顿策略
    private func applyRate() {
        let r = SpeedStore.rate
        if isLocal { player.playImmediately(atRate: r) } else { player.rate = r }
    }

    private func resumePlayback() {
        guard error == nil else { return }
        wantsPlayback = true
        applyRate()
        rate = SpeedStore.rate
        recomputePhase()
    }

    private func pausePlayback() {
        wantsPlayback = false
        player.pause()
        recomputePhase()
    }

    private var nearEnd: Bool { duration > 0 && displayTime >= duration - 0.6 }

    /// ⭐ 想播但播放器停着（停顿被系统置 rate=0）→ 立刻续上（限频 0.5s，避免死循环）
    private func kickIfStalled() {
        guard wantsPlayback, error == nil, !loading, !isSeekInProgress, !nearEnd,
              player.currentItem?.status == .readyToPlay,
              player.timeControlStatus == .paused,
              Date().timeIntervalSince(lastKickAt) > 0.5 else { return }
        lastKickAt = Date()
        applyRate()
    }

    /// 本地包等待太久：强制立即播放
    private func forceKick() {
        guard wantsPlayback, error == nil, !loading, !isSeekInProgress, !nearEnd,
              player.currentItem?.status == .readyToPlay else { return }
        lastKickAt = Date()
        player.playImmediately(atRate: SpeedStore.rate)
    }

    func setRate(_ r: Float) {
        SpeedStore.rate = r
        rate = r
        if wantsPlayback { applyRate() }
    }

    func seek(by delta: Double) { seek(to: displayTime + delta) }

    func seek(to t: Double) {
        requestSeek(to: t, tolerance: commitTolerance, savePosition: true)
    }

    private func requestSeek(to t: Double, tolerance: CMTime, savePosition: Bool) {
        guard let item = player.currentItem else { return }
        let upper = duration > 1 ? duration - 0.3 : max(t, 0)
        let clamped = min(max(0, t), upper)
        if savePosition { PositionStore.save(clamped, episodeKey); lastSavedAt = clamped }
        // 还没就绪：记下来，起播时再跳
        guard item.status == .readyToPlay, !loading else {
            pendingStart = clamped
            currentTime = clamped
            return
        }
        seekTarget = clamped
        currentTime = clamped
        chaseTarget = clamped
        chaseTolerance = tolerance
        if !isSeekInProgress { runChaseSeek() }
        recomputePhase()
    }

    private func runChaseSeek() {
        guard let target = chaseTarget, player.currentItem != nil else { finishSeek(); return }
        chaseTarget = nil
        isSeekInProgress = true
        let ig = itemGeneration
        let tol = chaseTolerance
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard ig == self.itemGeneration else { return }
                if let next = self.chaseTarget, abs(next - target) < 0.01 { self.chaseTarget = nil }
                if self.chaseTarget != nil { self.runChaseSeek() } else { self.finishSeek() }
            }
        }
    }

    private func finishSeek() {
        isSeekInProgress = false
        seekTarget = nil
        kickIfStalled()
        recomputePhase()
    }

    private func resetSeekState() {
        isSeekInProgress = false
        chaseTarget = nil
        seekTarget = nil
    }

    /// 拖动预览：本地包实时跳画面（像本地 mp4 一样），在线只预览时间不 seek（省流量）
    func previewScrub(_ t: Double) {
        isScrubbing = true
        scrubTime = t
        if isLocal { requestSeek(to: t, tolerance: .positiveInfinity, savePosition: false) }
    }
    func endScrub(_ t: Double) {
        scrubTime = t
        isScrubbing = false
        seek(to: t)
    }

    func setVolume(_ v: Float) {
        let nv = min(max(v, 0), 1)
        volume = nv
        player.volume = nv
        VolumeStore.value = nv
        if nv > 0, isMuted { isMuted = false; player.isMuted = false }
    }
    func nudgeVolume(_ d: Float) { setVolume(volume + d) }
    func toggleMute() { isMuted.toggle(); player.isMuted = isMuted }

    // MARK: - 状态机
    private func observeTimeControlStatus() {
        tcsObs = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in self.recomputePhase() }
        }
        waitReasonObs = player.observe(\.reasonForWaitingToPlay, options: [.new]) { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in self.recomputePhase() }
        }
    }

    private func recomputePhase() {
        if error != nil, player.timeControlStatus == .playing,
           player.currentItem?.status == .readyToPlay {
            error = nil
            loading = false
            wantsPlayback = true
        }
        if !loading { cancelLoadWatch() }

        let newPhase: Phase
        if error != nil {
            newPhase = .failed
        } else if loading {
            newPhase = .loading
        } else {
            switch player.timeControlStatus {
            case .playing:
                newPhase = .playing
            case .waitingToPlayAtSpecifiedRate:
                newPhase = wantsPlayback ? .buffering : .paused
            case .paused:
                newPhase = wantsPlayback ? .buffering : .paused
            @unknown default:
                newPhase = wantsPlayback ? .buffering : .paused
            }
        }

        let cameFromLoading = (phase == .loading)
        if phase != newPhase { phase = newPhase }

        let playing = (newPhase == .playing)
        if isPlaying != playing { isPlaying = playing }

        let intent = wantsPlayback && newPhase != .failed
        if intendsToPlay != intent { intendsToPlay = intent }

        let buffering = (newPhase == .buffering)
        if isBuffering != buffering {
            isBuffering = buffering
            if buffering { startWatchdog(immediate: cameFromLoading) } else { stopWatchdog() }
        }

        // ⭐ 想播却处于 paused（被系统停顿）→ 下一拍立即续播
        if buffering, player.timeControlStatus == .paused, !isSeekInProgress {
            Task { @MainActor [weak self] in self?.kickIfStalled() }
        }

        if playing {
            if showBusySpinner { showBusySpinner = false }
            if slowNetwork { slowNetwork = false }
            if offerManualRetry { offerManualRetry = false }
            if busyOverlayDismissed { busyOverlayDismissed = false }
        }

        updateSleepAssertion()
    }

    // MARK: - 卡顿看门狗
    private func startWatchdog(immediate: Bool) {
        watchdog?.cancel()
        if immediate { showBusySpinner = true }
        let local = isLocal
        watchdog = Task { @MainActor [weak self] in
            guard let self else { return }

            if !immediate {
                try? await Task.sleep(nanoseconds: self.spinnerDelay)
                guard !Task.isCancelled, self.isBuffering else { return }
                self.showBusySpinner = true
            }

            if local {
                // ⭐ 本地包：数据就在本机，卡住一定是播放器状态问题 → 快速逐级自救
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled, self.isBuffering else { return }
                self.forceKick()

                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled, self.isBuffering else { return }
                self.scheduleRecovery(hard: false)

                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled, self.isBuffering else { return }
                self.scheduleRecovery(hard: true)

                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled, self.isBuffering else { return }
                self.offerManualRetry = true
                return
            }

            try? await Task.sleep(nanoseconds: self.slowHintDelay)
            guard !Task.isCancelled, self.isBuffering else { return }
            self.slowNetwork = true

            try? await Task.sleep(nanoseconds: self.autoRecoverDelay)
            guard !Task.isCancelled, self.isBuffering else { return }
            self.scheduleRecovery(hard: self.recoveryAttempts >= 1)

            try? await Task.sleep(nanoseconds: self.manualRetryDelay)
            guard !Task.isCancelled, self.isBuffering else { return }
            self.offerManualRetry = true
        }
    }

    private func stopWatchdog() {
        watchdog?.cancel(); watchdog = nil
        if showBusySpinner { showBusySpinner = false }
        if slowNetwork { slowNetwork = false }
        if offerManualRetry { offerManualRetry = false }
    }

    private func startLoadWatch(_ gen: Int) {
        loadWatch?.cancel()
        let delay = loadTimeout
        loadWatch = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, gen == self.loadGeneration,
                  self.loading, self.error == nil else { return }
            self.slowNetwork = true
            self.offerManualRetry = true
        }
    }

    private func cancelLoadWatch() {
        loadWatch?.cancel(); loadWatch = nil
    }

    private func scheduleRecovery(hard: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.recoverNow(hard: hard)
        }
    }

    private func recoverNow(hard: Bool) async {
        guard !isRecovering, error == nil, let p = payload, let ep = current else { return }
        isRecovering = true
        defer { isRecovering = false }
        recoveryAttempts += 1
        lastRecoveryAt = Date()
        let at = displayTime

        if hard {
            // 本地也走原地重载：会重新取回环地址（服务器重启 / 端口变化都能自愈），代价极小
            await load(payload: p, episode: ep, startAt: at > 1 ? at : nil,
                       resetRecovery: false, record: false, inPlace: true)
        } else {
            requestSeek(to: at, tolerance: commitTolerance, savePosition: false)   // seek 完成后会自动续播
        }
    }

    func retryNow() {
        guard let p = payload, let ep = current else { return }
        let at = displayTime
        offerManualRetry = false
        Task { await load(payload: p, episode: ep, startAt: at > 1 ? at : nil,
                          resetRecovery: true, record: false) }
    }

    // MARK: - 画中画
    func attach(surface: PlayerSurfaceView) {
        guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        pip = AVPictureInPictureController(playerLayer: surface.playerLayer)
        pipReady = true
    }
    func togglePiP() {
        guard let p = pip else { return }
        if p.isPictureInPictureActive { p.stopPictureInPicture() } else { p.startPictureInPicture() }
    }

    // MARK: - 防休眠
    private func updateSleepAssertion() {
        let shouldHold = wantsPlayback && error == nil
        if shouldHold {
            if sleepToken == nil {
                sleepToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                    reason: "OVideo playback")
            }
        } else {
            releaseSleepAssertion()
        }
    }

    private func releaseSleepAssertion() {
        if let t = sleepToken {
            ProcessInfo.processInfo.endActivity(t)
            sleepToken = nil
        }
    }

    // MARK: - 清理
    func stop() {
        loadGeneration += 1
        itemGeneration += 1
        wantsPlayback = false
        player.pause()
        if let p = pip, p.isPictureInPictureActive { p.stopPictureInPicture() }
        teardownItemObservers()
        stopWatchdog()
        cancelLoadWatch()
        resetSeekState()
        releaseSleepAssertion()
        player.replaceCurrentItem(with: nil)
        pip = nil
        pipReady = false
        phase = .idle
        isPlaying = false; intendsToPlay = false; isBuffering = false
        busyOverlayDismissed = false
    }

    private func teardownItemObservers() {
        if let t = timeObs { player.removeTimeObserver(t); timeObs = nil }
        for o in [endObs, stallObs, failEndObs].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(o)
        }
        endObs = nil; stallObs = nil; failEndObs = nil
        statusObs?.invalidate(); statusObs = nil
        bufferEmptyObs?.invalidate(); bufferEmptyObs = nil
        keepUpObs?.invalidate(); keepUpObs = nil
    }
}

// MARK: - 自绘时间轴
struct TimelineSlider: View {
    let duration: Double
    let current: Double
    let buffered: Double
    var buffering: Bool = false
    let onScrub: (Double) -> Void
    let onCommit: (Double) -> Void

    @State private var dragging = false
    @State private var dragValue: Double = 0
    @State private var hoverX: CGFloat?
    @State private var hoverTime: Double = 0
    @State private var pulse = false

    private let barHeight: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let usable = duration > 0
            let ratio = usable ? min(max((dragging ? dragValue : current) / duration, 0), 1) : 0
            let bufRatio = usable ? min(max(buffered / duration, 0), 1) : 0
            let active = dragging || hoverX != nil
            let knob: CGFloat = active ? 13 : 9

            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: barHeight)
                Capsule().fill(Color.white.opacity(0.38))
                    .frame(width: w * CGFloat(bufRatio), height: barHeight)
                Capsule().fill(Color.accentColor)
                    .frame(width: w * CGFloat(ratio), height: barHeight)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(radius: 2)
                    .opacity(buffering && !dragging ? (pulse ? 0.35 : 1) : 1)
                    .offset(x: w * CGFloat(ratio) - knob / 2)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                guard usable else { return }
                switch phase {
                case .active(let p):
                    let x = min(max(0, p.x), w)
                    hoverX = x
                    hoverTime = duration * Double(x / w)
                case .ended:
                    if !dragging { hoverX = nil }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard usable else { return }
                        dragging = true
                        let x = min(max(0, v.location.x), w)
                        dragValue = duration * Double(x / w)
                        hoverX = x; hoverTime = dragValue
                        onScrub(dragValue)
                    }
                    .onEnded { v in
                        guard usable else { return }
                        let x = min(max(0, v.location.x), w)
                        dragging = false
                        onCommit(duration * Double(x / w))
                    }
            )
            .overlay(alignment: .topLeading) { tooltip(width: w) }
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: 22)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    @ViewBuilder private func tooltip(width: CGFloat) -> some View {
        if let x = hoverX, duration > 0 {
            Text(gwTimeString(dragging ? dragValue : hoverTime))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.15)))
                .fixedSize()
                .offset(x: min(max(x - 27, 0), max(width - 54, 0)), y: -28)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

// MARK: - 播放窗口
struct PlayerWindowView: View {
    let payload: PlayPayload
    @StateObject private var model = PlayerModel()
    @EnvironmentObject var auth: AuthManager
    @EnvironmentObject var lang: LanguageManager
    @ObservedObject private var quota = QuotaManager.shared
    @AppStorage("GW_AutoNext") private var autoNext = true

    @State private var showEpisodes = false
    @State private var showReport = false
    @State private var pendingEp: EpisodeItem?
    @State private var showConsume = false
    @State private var showSubscribe = false

    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var window: NSWindow?
    @State private var isFullScreen = false

    @FocusState private var isPlayPauseFocused: Bool

    private var modalUp: Bool { showReport || showSubscribe || showConsume || showEpisodes }
    private var currentIndex: Int {
        payload.episodes.firstIndex(where: { $0.url == model.current?.url }) ?? 0
    }
    private var barVisible: Bool {
        controlsVisible || !model.isPlaying || model.loading || model.isBuffering
    }
    private var busyVisible: Bool {
        model.error == nil && !model.busyOverlayDismissed
            && (model.loading || model.showBusySpinner)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PlayerSurface(player: model.player) { v in model.attach(surface: v) }
                .ignoresSafeArea()

            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active = phase { bumpControls() }
                }
                .onTapGesture(count: 2) { toggleFullScreen() }
                .onTapGesture(count: 1) { model.togglePlay() }

            if busyVisible {
                busyOverlay
                    .transition(.opacity)
            }

            if let e = model.error { errorOverlay(e) }

            VStack(spacing: 0) {
                Spacer()
                controlBar
            }
            .opacity(barVisible ? 1 : 0)
            .allowsHitTesting(barVisible)
            .animation(.easeInOut(duration: 0.22), value: barVisible)

            extraShortcuts
        }
        .animation(.easeInOut(duration: 0.2), value: busyVisible)
        .frame(minWidth: 720, minHeight: 420)
        .background(WindowAccessor { w in if window !== w { window = w } })
        .navigationTitle(isFullScreen ? "" : "\(payload.seriesTitle) · \(model.current?.name ?? payload.episodeName)")
        .toolbar(isFullScreen ? .hidden : .visible)
        .toolbar {
            ToolbarItemGroup {
                if model.isLocal {
                    Label(lang.t("离线", "Offline"), systemImage: "arrow.down.circle.fill")
                        .foregroundStyle(.green)
                }
                Button { showReport = true } label: {
                    Label(lang.t("反馈修复", "Report"), systemImage: "wrench.and.screwdriver")
                }
            }
        }
        .task {
            let ep = payload.episodes.first(where: { $0.url == payload.episodeKey })
                ?? EpisodeItem(number: "1", name: payload.episodeName, url: payload.episodeKey)
            model.onEnded = {
                let auto = UserDefaults.standard.object(forKey: "GW_AutoNext") as? Bool ?? true
                if auto { jump(1) }
            }

            if HLSDownloadManager.shared.localURL(forEpisodeKey: ep.url) != nil {
                await model.load(payload: payload, episode: ep)
            } else {
                select(ep)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                isPlayPauseFocused = true
            }
        }
        .onDisappear {
            hideTask?.cancel()
            model.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
            if (n.object as? NSWindow) === window { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { n in
            if (n.object as? NSWindow) === window { isFullScreen = false }
        }
        .onChangeCompat(of: model.isPlaying) { playing in
            if playing { bumpControls() } else { controlsVisible = true; hideTask?.cancel() }
        }
        .onChangeCompat(of: model.isBuffering) { buffering in
            if buffering {
                controlsVisible = true
                hideTask?.cancel()
                NSCursor.setHiddenUntilMouseMoves(false)
            }
        }
        .sheet(isPresented: $showReport) {
            ReportSheet(title: "\(payload.seriesTitle) · \(model.current?.name ?? "")",
                        sourceURL: payload.sourceURL ?? payload.episodeKey,
                        episodeURL: model.current?.url ?? payload.episodeKey,
                        channel: payload.channelName, episode: model.current?.name,
                        realURL: nil)
        }
        .sheet(isPresented: $showSubscribe) { SubscriptionView() }
        .alert(lang.t("使用免费点数", "Use 1 Free Pass"), isPresented: $showConsume) {
            Button(lang.t("取消", "Cancel"), role: .cancel) { pendingEp = nil }
            Button(lang.t("确认使用", "Confirm")) { Task { await consumeAndPlay() } }
        } message: {
            Text(quota.consumeNote(lang.isEnglish) + "\n" + quota.remainingSummary(lang.isEnglish))
        }
    }

    // MARK: 忙碌 / 卡顿遮罩
    private var busyOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.large)
                .tint(.white)

            Text(busyText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)

            if model.offerManualRetry {
                HStack(spacing: 10) {
                    Button(lang.t("重新加载", "Reload")) { model.retryNow() }
                        .buttonStyle(.borderedProminent)
                    Button(lang.t("反馈修复", "Report")) { showReport = true }
                        .buttonStyle(.bordered)
                    Button(lang.t("关闭", "Close")) { model.dismissBusyOverlay() }
                        .buttonStyle(.bordered)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white.opacity(0.08)))
        .overlay(alignment: .topTrailing) {
            if model.offerManualRetry {
                closeButton { model.dismissBusyOverlay() }
            }
        }
        .allowsHitTesting(model.offerManualRetry)
        .accessibilityLabel(busyText)
    }

    private var busyText: String {
        if model.offerManualRetry {
            return lang.t("加载一直没完成，可以重新加载或换个线路",
                          "Still not loading. Try reloading or another source.")
        }
        if model.loading { return lang.t("正在加载…", "Loading…") }
        if model.slowNetwork {
            return lang.t("网络似乎不太稳定，正在缓冲…", "Network seems unstable, buffering…")
        }
        return lang.t("缓冲中…", "Buffering…")
    }

    private func closeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.white.opacity(0.75))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .padding(8)
        .help(lang.t("关闭 (Esc)", "Close (Esc)"))
    }

    // MARK: 错误层
    private func errorOverlay(_ e: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40)).foregroundStyle(.orange)
            Text(e).foregroundStyle(.white)
                .multilineTextAlignment(.center).frame(maxWidth: 420)
            HStack {
                Button(lang.t("重试", "Retry")) {
                    if let c = model.current {
                        Task { await model.load(payload: payload, episode: c, record: false) }
                    }
                }
                Button(lang.t("反馈修复", "Report")) { showReport = true }
                Button(lang.t("关闭", "Close")) { model.dismissError() }
            }
        }
        .padding(24)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
        .overlay(alignment: .topTrailing) { closeButton { model.dismissError() } }
    }

    // MARK: 控制条
    private var controlBar: some View {
        VStack(spacing: 4) {
            TimelineSlider(duration: model.duration,
                           current: model.displayTime,
                           buffered: model.bufferedTime,
                           buffering: model.isBuffering,
                           onScrub: { model.previewScrub($0) },
                           onCommit: { model.endScrub($0) })

            HStack(spacing: 14) {
                Text(gwTimeString(model.displayTime))
                    .font(.system(size: 11).monospacedDigit())
                Text("/").font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
                Text(gwTimeString(model.duration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))

                if model.isBuffering {
                    HStack(spacing: 5) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(.white)
                            .scaleEffect(0.7)
                            .frame(width: 14, height: 14)
                        Text(lang.t("缓冲中", "Buffering"))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .transition(.opacity)
                }

                Spacer(minLength: 8)

                if payload.episodes.count > 1 {
                    ctrl("backward.end.fill", size: 13,
                         help: lang.t("上一集 (⌘[)", "Previous episode (⌘[)")) { jump(-1) }
                        .disabled(currentIndex <= 0)
                        .keyboardShortcut("[", modifiers: .command)
                        .focusable(false)
                }

                ctrl("gobackward.15", size: 19,
                     help: lang.t("后退 15 秒 (J)", "Back 15s (J)")) { model.seek(by: -15) }
                    .focusable(false)

                ctrl(model.intendsToPlay ? "pause.fill" : "play.fill", size: 22,
                     help: lang.t("播放 / 暂停 (空格)", "Play / Pause (Space)")) { model.togglePlay() }
                    .keyboardShortcut(.space, modifiers: [])
                    .focused($isPlayPauseFocused)
                    .accessibilityLabel(model.intendsToPlay
                                        ? lang.t("暂停", "Pause")
                                        : lang.t("播放", "Play"))

                ctrl("goforward.15", size: 19,
                     help: lang.t("前进 15 秒 (L/D)", "Forward 15s (L/D)")) { model.seek(by: 15) }
                    .focusable(false)

                if payload.episodes.count > 1 {
                    ctrl("forward.end.fill", size: 13,
                         help: lang.t("下一集 (⌘])", "Next episode (⌘])")) { jump(1) }
                        .disabled(currentIndex >= payload.episodes.count - 1)
                        .keyboardShortcut("]", modifiers: .command)
                        .focusable(false)
                }

                Spacer(minLength: 8)

                volumeControl
                speedMenu

                if payload.episodes.count > 1 {
                    ctrl("list.bullet", size: 14,
                         help: lang.t("选集", "Episodes")) { showEpisodes = true }
                        .popover(isPresented: $showEpisodes) { episodePopover }
                        .focusable(false)
                }
                if model.pipReady {
                    ctrl(model.isPiPActive ? "pip.exit" : "pip.enter", size: 14,
                         help: lang.t("画中画", "Picture in Picture")) { model.togglePiP() }
                        .focusable(false)
                }
                ctrl(isFullScreen ? "arrow.down.right.and.arrow.up.left"
                                  : "arrow.up.left.and.arrow.down.right",
                     size: 14,
                     help: lang.t("全屏 (F)", "Full screen (F)")) { toggleFullScreen() }
                    .keyboardShortcut("f", modifiers: [])
                    .focusable(false)
            }
            .frame(height: 34)
            .animation(.easeInOut(duration: 0.18), value: model.isBuffering)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .foregroundStyle(.white)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.28), .black.opacity(0.8)],
                           startPoint: .top, endPoint: .bottom)
        )
        .onContinuousHover { phase in
            if case .active = phase { controlsVisible = true; hideTask?.cancel() }
            else { bumpControls() }
        }
    }

    private func ctrl(_ icon: String, size: CGFloat, help: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .frame(width: max(size + 10, 26), height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var volumeControl: some View {
        HStack(spacing: 5) {
            Button {
                model.toggleMute()
            } label: {
                Image(systemName: model.isMuted || model.volume == 0 ? "speaker.slash.fill"
                      : (model.volume < 0.45 ? "speaker.wave.1.fill" : "speaker.wave.2.fill"))
                    .font(.system(size: 12))
                    .frame(width: 20, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(lang.t("静音 (M)", "Mute (M)"))

            Slider(value: Binding(get: { Double(model.volume) },
                                  set: { model.setVolume(Float($0)) }), in: 0...1)
                .frame(width: 72)
                .controlSize(.mini)
        }
    }

    private var speedMenu: some View {
        Menu {
            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { r in
                Button {
                    model.setRate(Float(r))
                } label: {
                    HStack {
                        Text("\(r, specifier: "%g")x")
                        if abs(model.rate - Float(r)) < 0.01 { Image(systemName: "checkmark") }
                    }
                }
            }
            Divider()
            Toggle(lang.t("播完自动下一集", "Auto play next"), isOn: $autoNext)
        } label: {
            Text("\(model.rate, specifier: "%g")x")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .frame(width: 36)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(lang.t("倍速", "Speed"))
    }

    private var extraShortcuts: some View {
        Group {
            Button("") { model.togglePlay() }.keyboardShortcut("k", modifiers: [])
            Button("") { model.seek(by: -15) }.keyboardShortcut("a", modifiers: [])
            Button("") { model.togglePlay() }.keyboardShortcut("s", modifiers: [])
            Button("") { model.seek(by: 15) }.keyboardShortcut("d", modifiers: [])
            Button("") { model.seek(by: -15) }.keyboardShortcut("j", modifiers: [])
            Button("") { model.seek(by: 15)  }.keyboardShortcut("l", modifiers: [])

            Button("") { model.togglePlay() }.keyboardShortcut("p", modifiers: .command)
            Button("") { model.seek(by: -5) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { model.seek(by: 5) }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { model.nudgeVolume(0.05) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("") { model.nudgeVolume(-0.05) }.keyboardShortcut(.downArrow, modifiers: [])
            Button("") { model.toggleMute() }.keyboardShortcut("m", modifiers: [])
            Button("") { model.retryNow() }.keyboardShortcut("r", modifiers: .command)

            // ⭐ Esc：优先关闭浮窗，其次退出全屏
            Button("") { handleEscape() }.keyboardShortcut(.escape, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .disabled(modalUp)
    }

    private func handleEscape() {
        if model.error != nil { model.dismissError(); return }
        if busyVisible, model.offerManualRetry { model.dismissBusyOverlay(); return }
        if isFullScreen { toggleFullScreen() }
    }

    // MARK: 控制条自动隐藏
    private func bumpControls() {
        controlsVisible = true
        hideTask?.cancel()
        guard model.isPlaying, !model.isBuffering, !modalUp else { return }
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, model.isPlaying, !model.isBuffering, !modalUp else { return }
            withAnimation(.easeOut(duration: 0.25)) { controlsVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    // MARK: 全屏
    private func toggleFullScreen() {
        (window ?? NSApp.keyWindow)?.toggleFullScreen(nil)
    }

    // MARK: 选集
    private var episodePopover: some View {
        let cachedKeys = HLSDownloadManager.shared.completedKeys      // ⭐ 只算一次
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 8)], spacing: 8) {
                ForEach(payload.episodes) { ep in
                    let isCur = ep.url == model.current?.url
                    let cached = cachedKeys.contains(ep.url)
                    Button {
                        showEpisodes = false; select(ep)
                    } label: {
                        Text(ep.name)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(2).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity).frame(height: 40)
                            .background(isCur ? Color.accentColor.opacity(0.85)
                                              : Color.secondary.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(isCur ? .white : .primary)
                            .overlay(alignment: .topTrailing) {
                                if cached {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 9)).foregroundStyle(.blue).padding(2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
        }
        .frame(width: 380, height: 300)
    }

    private func jump(_ delta: Int) {
        let i = currentIndex + delta
        guard i >= 0, i < payload.episodes.count else { return }
        select(payload.episodes[i])
    }

    private func select(_ ep: EpisodeItem) {
        if HLSDownloadManager.shared.localURL(forEpisodeKey: ep.url) != nil {
            Task { await model.load(payload: payload, episode: ep) }
            return
        }
        switch decideAccess(episodeKey: ep.url, auth: auth, quota: quota) {
        case .allowed:      Task { await model.load(payload: payload, episode: ep) }
        case .needLogin:    auth.signInWithApple()
        case .needConsume:  pendingEp = ep; showConsume = true
        case .exhausted:    showSubscribe = true
        }
    }

    private func consumeAndPlay() async {
        guard let ep = pendingEp else { return }
        let uid = QuotaManager.currentUserId(auth: auth)
        let r = await quota.unlock(userId: uid, episodeKey: ep.url,
                                  title: "\(payload.seriesTitle) · \(ep.name)")
        switch r {
        case .success, .alreadyUnlocked: await model.load(payload: payload, episode: ep)
        default: showSubscribe = true
        }
        pendingEp = nil
    }
}

// MARK: - 观看记录
struct HistoryView: View {
    @ObservedObject var store = PlayRecordStore.shared
    @ObservedObject var app = AppState.shared
    @EnvironmentObject var lang: LanguageManager
    @EnvironmentObject var auth: AuthManager
    @ObservedObject var quota = QuotaManager.shared
    @Environment(\.openWindow) private var openWindow
    @State private var showSubscribe = false

    var body: some View {
        Group {
            if store.records.isEmpty {
                ContentUnavailableViewCompat(
                    title: lang.t("暂无观看记录", "No history"),
                    message: "",
                    systemImage: "clock.badge.questionmark")
            } else {
                List {
                    ForEach(store.records, id: \.videoURL) { r in
                        row(for: r)
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle(lang.t("观看记录", "History"))
        .toolbar {
            if !store.records.isEmpty {
                Button(lang.t("清空", "Clear All"), role: .destructive) { store.clear() }
            }
        }
        .sheet(isPresented: $showSubscribe) { SubscriptionView() }
    }

    @ViewBuilder
    private func row(for r: PlayRecord) -> some View {
        HStack(spacing: 12) {
            // ⭐ 图片 + 文字：点击 → 详情页（Button 会优先消费点击）
            Button { openDetail(r) } label: {
                HStack(spacing: 12) {
                    CachedImage(url: VideoAPI.coverURL(r.coverImage))
                        .frame(width: 42, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 5))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.videoTitle).font(.callout.weight(.semibold))
                        Text(r.episodeName).font(.caption).foregroundStyle(Color.accentColor)
                        Text(gwDateFormatter.string(from: r.playTime))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer()   // ⭐ 这块空白区域点击 → 播放（由外层 onTapGesture 处理）

            Button { play(r) } label: {
                Image(systemName: "play.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)

            Button { store.remove(r) } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { play(r) }                     // ⭐ 空白处 → 直接播放
    }

    private func openDetail(_ r: PlayRecord) {
        Task {
            // 没有系列地址（老数据等）时，退化为按片名搜索
            guard let src = r.sourceURL, !src.isEmpty else {
                app.path.append(Route.search(r.videoTitle))
                return
            }

            let item: VideoItem
            if let detail = await VideoAPI.fetchDetail(url: src) {
                item = detail
            } else {
                // 详情接口失败时用轻量数据兜底，详情页会自己加载选集
                item = VideoItem(seriesName: r.videoTitle, sourceURL: src, cover: r.coverImage)
            }
            app.path.append(Route.detail(item))
        }
    }

    private func play(_ r: PlayRecord) {
        Task {
            switch decideAccess(episodeKey: r.videoURL, auth: auth, quota: quota) {
            case .allowed:
                break
            case .needLogin:
                auth.signInWithApple(); return
            case .needConsume:
                let uid = QuotaManager.currentUserId(auth: auth)
                let res = await quota.unlock(userId: uid, episodeKey: r.videoURL,
                                             title: "\(r.videoTitle) · \(r.episodeName)")
                if case .quotaExceeded = res { showSubscribe = true; return }
                if case .failed = res { showSubscribe = true; return }
            case .exhausted:
                showSubscribe = true; return
            }

            let fallback = EpisodeItem(number: "1", name: r.episodeName, url: r.videoURL)
            var eps: [EpisodeItem] = [fallback]
            if let src = r.sourceURL, !src.isEmpty,
               let best = optimalChannels((try? await VideoAPI.fetchPlaylist(url: src)) ?? []).first {
                let list = best.episodeItems()
                eps = list.contains(where: { $0.url == r.videoURL }) ? list : [fallback]
            }

            openWindow(id: "player", value: PlayPayload(
                seriesTitle: r.videoTitle, episodeName: r.episodeName, episodeKey: r.videoURL,
                sourceURL: r.sourceURL, cover: r.coverImage, channelName: r.channelName,
                episodes: eps, playSource: "history"))
        }
    }
}

// MARK: - 兼容工具
private let gwDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    return f
}()