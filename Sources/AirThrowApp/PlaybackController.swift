import Foundation
import AVFoundation
import AudioToolbox
import AVKit
import Network
import MediaPlayer
import Combine
import AppKit
import ImageIO
#if SWIFT_PACKAGE
import AirThrowCore
#endif

struct HTTPLoginRequest: Identifiable {
    let id = UUID()
    let challenge: HTTPLoginChallenge
    let retry: Bool
    var submitting = false
    var username = ""
}

struct PlaylistConnectionDraft: Identifiable {
    enum Kind: String { case xtream = "Xtream Server", m3u = "M3U Playlist" }
    let id = UUID()
    let kind: Kind
    var existingID: UUID?
    var libraryID: UUID?
    var name = ""
    var address = ""
    var originalAddress = ""
    var format: XtreamPlaylist.StreamFormat = .hls
}

enum InspectorPage { case history, channels, playlist, xtream }

/// Saved configurations remain visible before their catalogs are loaded.
struct IPTVPlaylistSummary: Identifiable {
    let id: UUID
    let title: String
}

/// One loaded M3U catalog; the window shows only its title.
struct IPTVLibraryPlaylist: Identifiable, Equatable {
    let id: UUID
    let source: URL
    var title: String
    var catalog: IPTVCatalog
    var historyEntryID: UUID? = nil
}

private final class ShutdownResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func finish() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

@MainActor
final class PlaybackController: ObservableObject {
    private struct LoadPreferences {
        let conversion: ConversionPolicy
        let preferQuality: Bool
        /// Captured with the load so a delayed resolution uses the enhancement
        /// chosen when the user asked for it, not a later UI change.
        let enhancement: VideoEnhancement
        let upscaler: VideoUpscaler
        /// Preparation walks Settings order instead of keeping `upscaler`.
        var followsUpscalerRanking: Bool
        let enhancementOutput4K: Bool
        /// Keeps Automatic's current presentation while its processing preset
        /// changes, without turning it into an explicit source choice in status.
        let pinnedSourceID: String?
        let subtitle: SubtitlePreference?
        var audioProcessing = AudioProcessingOptions()
        var externalSubtitles: ExternalSubtitles? = nil
        var recognizeImageSubtitles = false
        var resumePosition: Double? = nil
        var resumeDuration: Double? = nil
        var followsLive = true
    }
    private enum SubtitlePreference {
        case off
        case track(language: String?, name: String)
    }
    private struct QueueState {
        let title: String
        var entries: [PlaylistEntry]
        let truncated: Bool
        var currentIndex: Int
        var skipped: Set<Int> = []
        var repeatMode: MPRepeatType = .off
        var shuffled: [Int]?

        mutating func append(_ entry: PlaylistEntry) {
            shuffled?.append(entries.count)
            entries.append(entry)
        }

        func adjacent(to index: Int, direction: Int) -> Int? {
            let position = (shuffled?.firstIndex(of: index) ?? index) + direction
            if entries.indices.contains(position) { return shuffled?[position] ?? position }
            guard repeatMode == .all, !entries.isEmpty else { return nil }
            let wrapped = direction > 0 ? 0 : entries.count - 1
            return shuffled?[wrapped] ?? wrapped
        }

        func playable(_ direction: Int) -> Int? {
            var index = currentIndex
            for _ in entries.indices {
                guard let next = adjacent(to: index, direction: direction) else { return nil }
                if entries[next].url != nil { return next }
                index = next
            }
            return nil
        }

        var hasPrevious: Bool { playable(-1) != nil }
        var hasNext: Bool { playable(1) != nil }
    }

    @Published private(set) var player: AVPlayer
    private var recoveredPlayer = false
    private var deliveryMonitor: NWPathMonitor?
    private var deliveryUpdate: Task<Void, Never>?
    @Published private(set) var snapshot = PlaybackSnapshot()
    @Published private(set) var notice: String?
    @Published private(set) var externalSubtitles: ExternalSubtitles?
    @Published private(set) var recognizeImageSubtitles = false
    @Published private(set) var pendingSeek: Double?
    @Published private(set) var httpLoginRequest: HTTPLoginRequest?
    /// Every imported M3U stays in the library. `iptvCatalog` is the selected one.
    @Published private(set) var iptvPlaylists: [IPTVLibraryPlaylist] = []
    @Published private(set) var selectedIPTVPlaylistID: UUID?
    var iptvCatalog: IPTVCatalog? {
        iptvPlaylists.first { $0.id == selectedIPTVPlaylistID }?.catalog
    }
    private var iptvSourceURL: URL? {
        iptvPlaylists.first { $0.id == selectedIPTVPlaylistID }?.source
    }
    @Published private(set) var xtreamLibrary: XtreamLibrary?
    @Published private(set) var selectedXtreamSection: XtreamSection = .live
    var savedIPTVPlaylists: [MediaHistoryEntry] { history.filter { $0.kind == .iptv } }
    var iptvPlaylistSources: [IPTVPlaylistSummary] {
        var result = iptvPlaylists.map { IPTVPlaylistSummary(id: $0.id, title: $0.title) }
        for entry in savedIPTVPlaylists where !iptvPlaylists.contains(where: { $0.historyEntryID == entry.id }) {
            result.append(IPTVPlaylistSummary(id: entry.id, title: entry.title))
        }
        return result
    }

    var savedXtreamPlaylists: [MediaHistoryEntry] { history.filter { $0.kind == .xtream } }
    var xtreamPlaylists: [XtreamPlaylistSummary] {
        var result = savedXtreamPlaylists.map { XtreamPlaylistSummary(id: $0.id, title: $0.title) }
        if let library = xtreamLibrary, !result.contains(where: { $0.id == library.id }) {
            result.append(XtreamPlaylistSummary(id: library.id, title: library.title))
        }
        return result
    }
    @Published private(set) var saveXtreamCatalogs: Bool
    private let xtreamCatalogStore: XtreamCatalogStore
    private let xtreamCatalogDefaults: UserDefaults
    private var catalogPersistenceTask: Task<Void, Never>?
    @Published private(set) var iptvImporting = false
    @Published private(set) var iptvImportError: String?
    /// Sign-in started from the Xtream sheet. Failures stay in the sheet
    /// instead of the playback footer, and the sheet stays up until this ends.
    @Published private(set) var xtreamSigningIn = false
    @Published private(set) var xtreamSignInError: String?
    @Published private(set) var selectedIPTVChannelID: UUID?
    @Published private(set) var history: [MediaHistoryEntry] = []
    @Published var inspectorPage: InspectorPage = .history
    @Published private(set) var sourceInput: String?
    private let historyStore: MediaHistoryStore
    private let videoPlaylistStore: VideoPlaylistStore
    @Published private(set) var videoPlaylists: [VideoPlaylist] = []
    @Published private(set) var localDebugPlayback = false
    @Published private(set) var playbackLogEnabled: Bool
    @Published private(set) var playbackLogFailed = false
    private let playbackLog: PlaybackLog
    private var playbackLogTask: Task<Void, Never>?
    var playbackLogURL: URL { playbackLog.fileURL }

    func setPlaybackLogEnabled(_ enabled: Bool) {
        playbackLogFailed = false
        playbackLogEnabled = enabled
        playbackDefaults.set(enabled, forKey: PlaybackLog.preferenceKey)
        playbackLog.setEnabled(enabled)
        updatePlaybackLogTimer()
        if enabled { refresh() }
    }

    func showPlaybackLogs() async {
        await playbackLog.flush()
        if FileManager.default.fileExists(atPath: playbackLogURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([playbackLogURL])
        }
    }

    private func updatePlaybackLogTimer() {
        playbackLogTask?.cancel(); playbackLogTask = nil
        guard playbackLogEnabled else { return }
        // Native periodic-time callbacks can stop during preparation/stalls.
        playbackLogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.playbackLogEnabled else { return }
                self.refresh()
            }
        }
    }
    private var debugWindow: NSWindow?
    private var debugWindowObservation: AnyCancellable?
    var playbackOutputAvailable: Bool { localDebugPlayback || player.isExternalPlaybackActive }

    func setLocalDebugPlayback(_ enabled: Bool, showWindow: Bool = true) {
        guard enabled != localDebugPlayback else { return }
        guard !enabled || !player.isExternalPlaybackActive else {
            notice = "Disconnect AirPlay before enabling local debug playback."
            return
        }
        stop()
        localDebugPlayback = enabled
        player.allowsExternalPlayback = !enabled && integratesWithSystemPlayback
        if enabled && showWindow {
            let view = AVPlayerView()
            view.player = player
            view.controlsStyle = .none
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 450),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "AirThrow — Local Debug Playback"
            window.isReleasedWhenClosed = false
            window.contentView = view
            debugWindow = window
            debugWindowObservation = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
                .sink { [weak self] _ in
                    Task { @MainActor in self?.setLocalDebugPlayback(false) }
                }
            window.center()
            window.makeKeyAndOrderFront(nil)
        } else if !enabled {
            debugWindowObservation = nil
            (debugWindow?.contentView as? AVPlayerView)?.player = nil
            debugWindow?.close(); debugWindow = nil
        }
        refresh()
    }

    private var pendingHistoryURL: URL?
    private var playbackHistoryID: UUID?
    private var lastHistoryCheckpoint: ContinuousClock.Instant?
    private var iptvImportTask: Task<Void, Never>?
    private var iptvImportID = UUID()
    private let loadIPTVCatalog: @Sendable (URL) async throws -> IPTVCatalog
    private var httpLoginContinuation: CheckedContinuation<HTTPLoginCredentials, Error>?
    let networkLibrary: NetworkLibraryModel
    private var sharePlayback: SharePlayback?
    private var retiredSharePlayback: SharePlayback?
    private var authenticatedMedia: HTTPMediaRelay?
    private var variantMediaRelay: HTTPMediaRelay?
    private var retiredVariantMediaRelay: HTTPMediaRelay?
    private var retiredAuthenticatedMedia: HTTPMediaRelay?
    private let checkHTTPAuthentication: (@MainActor @Sendable (URL, HTTPLoginCredentials?) async throws -> HTTPLoginChallenge?)?
    private var observations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var loadTask: Task<Void, Never>?
    private var enhancementJob: (id: UUID, preferences: LoadPreferences)?
    var requestedEnhancement: VideoEnhancement { enhancementJob?.preferences.enhancement ?? videoEnhancement }
    var requestedImageRecognition: Bool { enhancementJob?.preferences.recognizeImageSubtitles ?? recognizeImageSubtitles }
    var requestedOutput4K: Bool { enhancementJob?.preferences.enhancementOutput4K ?? enhancementOutput4K }
    private struct StagedEnhancement {
        let media: PreparedMedia
        let asset: AVURLAsset
        let relay: HTTPMediaRelay?
        let trace: PreparationDiagnosticRecorder
    }
    private var sampledVideo: StreamingVideoCharacteristics?
    private var hlsVariants: [HLSVariantSummary]?
    private var hlsVariantCount: Int?
    private var sampleInspectionStatus: PlaybackDiagnostics.SampleInspectionStatus?
    private var preparationInputRelay: HTTPMediaRelay?
    private var lastLivePipeline: LivePipelineDiagnostics?
    private var lastFailureDiagnostics: PlaybackDiagnostics?
    private var preparationTrace: PreparationDiagnosticRecorder?
    private var failureLogTask: Task<Void, Never>?
    private var diagnosticsCache: PlaybackDiagnostics?
    private var diagnosticsCacheItem: ObjectIdentifier?
    private var diagnosticsCacheStatus: AVPlayerItem.Status?
    private var diagnosticsCacheTime: ContinuousClock.Instant?
    private var diagnosticsFormatTask: Task<Void, Never>?
    private var cachedSourceOptions: [SourceOptionSnapshot]?
    private var cachedSourceOptionsToken = ""
    private var loadingLiveChannel = false
    private var assetErrorCode: Int?
    private var assetFailureErrors: [MediaErrorCode]?
    private var inspectFirstLiveInput: Bool
    private let enableCompatibilityFallback: Bool
    private var drainingLoads: [UUID: Task<Void, Never>] = [:]
    private var loadingAsset: AVURLAsset?
    private var timeoutTask: Task<Void, Never>?
    private var probeTask: Task<Void, Never>?
    private var probeRestoreTask: Task<Void, Never>?
    private var probeRestoreSeekID: UUID?
    private var probeRestoreSeekFinished: Bool?
    private var generation = UUID()
    private var seekID: UUID?
    private var seekPreparationTask: Task<Void, Never>?
    private var seekTimeoutTask: Task<Void, Never>?
    private var seekPlayWhenReady = false
    private var seekPreparationReady = false
    private var seekNativeFinished: Bool?
    private var probeID = UUID()
    private var loadPreferences: LoadPreferences?
    private var loading = false
    private var resolving = false
    private var preparing = false
    private var selectedSource: ResolvedSource?
    private var selectedQuality: String?
    /// Per-item enhancement preference captured for the current item. Reset to
    /// `.original` for every new item; a source-quality change keeps it.
    private var videoEnhancement: VideoEnhancement = .original
    private var videoUpscaler: VideoUpscaler = .automatic
    private var followsUpscalerRanking = false
    /// Why playback moved down the upscaler ranking. Stays with this item after the notice clears.
    @Published private(set) var upscalerNote: String?
    @Published private(set) var superResolutionModelReady = SuperResolutionSupport.standardModelReady
    @Published private(set) var downloadingSuperResolutionModel = false
    @Published private(set) var superResolutionDownloadError: String?

    func downloadSuperResolutionModel() async {
        guard !downloadingSuperResolutionModel else { return }
        downloadingSuperResolutionModel = true
        superResolutionDownloadError = nil
        defer { downloadingSuperResolutionModel = false; superResolutionModelReady = SuperResolutionSupport.standardModelReady }
        do { try await SuperResolutionSupport.downloadStandardModel() }
        catch { superResolutionDownloadError = "Could not download the AI Standard model. Check the connection and try again." }
    }
    @Published private(set) var audioProcessing = AudioProcessingOptions()
    @Published private(set) var enhancementOutput4K = false
    private var inspectedSourceHeight: (url: URL, height: Double)?
    func sourceHeight(for sourceID: String? = nil) -> Double? {
        let source: ResolvedSource?
        let height: Double?
        if let sourceID {
            if sourceID == "automatic" {
                source = try? MediaSelector.select(sourceCandidates, policy: conversionPolicy,
                                                    preferQuality: preferQuality)
                height = source.flatMap { Self.candidatesHeight(for: $0, in: sourceCandidates) }
            } else if let index = candidateIndex(forOptionID: sourceID) {
                source = sourceCandidates[index].source
                height = sourceCandidates[index].height
            } else { return nil }
        } else {
            source = selectedSource
            height = source.flatMap { Self.candidatesHeight(for: $0, in: sourceCandidates) }
        }
        return height ?? (inspectedSourceHeight?.url == source?.url ? inspectedSourceHeight?.height : nil)
    }
    func canUpscale(output4K: Bool, sourceID: String? = nil) -> Bool {
        guard let height = sourceHeight(for: sourceID) else { return true }
        return height < (output4K ? 2160 : 1080)
    }
    var requires4KOutput: Bool { requires4KOutput(for: nil) }
    func requires4KOutput(for sourceID: String?) -> Bool {
        (sourceHeight(for: sourceID) ?? 0) > 1080
    }
    private var originalSourceURL: URL?
    private var sourceCandidates: [MediaCandidate] = []
    private var sourceChoice: String?
    private var selectedNativeAudioID: String?
    private var nativeAudioGroup: AVMediaSelectionGroup?
    private var nativeAudioTitles: [Int: String] = [:]
    private var nativeSubtitleGroup: AVMediaSelectionGroup?
    private var nativeSubtitleTitles: [Int: String] = [:]
    private var subtitlePreference: SubtitlePreference?
    private var changingSource = false
    private var sourceOptionsGeneration = UUID()
    private var actualPlaybackPath: PlaybackPath?
    @Published private(set) var allowVideoConversion: Bool
    @Published private(set) var preferQuality: Bool
    private var preparedMedia: PreparedMedia?
    private var retiredPreparedMedia: PreparedMedia?
    private let prepareSource: (@Sendable (ResolvedSource) async throws -> PreparedMedia)?
    private var websiteURL: URL?
    private var retriedResolution = false
    private let resolveCandidates: @Sendable (URL) async throws -> [MediaCandidate]
    private let inspectVideoEvidence: @Sendable (URL) async -> Bool
    private let inspectStreamingVideo: @Sendable (URL) async -> StreamingVideoCharacteristics?
    private let makePlayerItem: @MainActor (AVURLAsset) -> AVPlayerItem
    private let resolvePlaylist: @Sendable (URL) async throws -> ResolvedPlaylist
    private let afterPlaybackBehavior: @MainActor () -> AfterPlaybackBehavior
    private var ended = false
    private var hasPlayed = false
    private var probing = false
    private var probeRestoring = false
    private var probeRestoreFailed = false
    private var hasOpenedPicker = false
    private var pickerIsOpen = false
    private var probeWhenReady = false
    // The requested item is separate from the paused item retained in AVPlayer
    // while its replacement loads. Routing belongs to the long-lived player.
    private var mediaItem: AVPlayerItem?
    @Published private(set) var showReceiverWaitingScreen: Bool
    private let waitingScreenURL: () -> URL?
    private lazy var waitingScreen = makeWaitingScreen()
    private func makeWaitingScreen() -> ReceiverWaitingScreen {
        ReceiverWaitingScreen(player: player, mediaURL: waitingScreenURL,
        changed: { [weak self] in self?.refresh() },
        failed: { [weak self] in self?.notice = "The TV waiting screen could not be opened. You can still load a video." })
    }
    private var probePosition: Double = 0
    private var wasExternal = false
    private var failure: String?
    private var failureReason: MediaFailureReason?
    /// Hides the failed-item message without changing the failed playback state.
    private var playbackErrorDismissed = false
    private var hasAudio: Bool?
    private var hasVideo = false
    private var title = "No video loaded"
    /// Prototype launches must not touch the shared media-key or Now Playing centers.
    private let integratesWithSystemPlayback: Bool
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private(set) var nowPlayingLanguages = NowPlayingLanguages()
    let timelinePreviews = TimelinePreviewStore()
    private let nowPlayingArtwork = NowPlayingArtworkLoader()
    private var metricsObserver: (any PlaybackMetricsObserving)?
    private var liveFollowRequested = true
    private var activity: NSObjectProtocol?
    // AVPlayer can briefly report paused during an active AirPlay session.
    // Keep idle sleep prevention tied to the requested session, not that sample.
    private var playbackRequested = false
    private var observedPlaying = false
    private var queueSnapshot: PlaybackQueueSnapshot?
    private struct Upcoming {
        let index: Int
        let url: URL
        let candidates: [MediaCandidate]
        let asset: AVURLAsset?
        var item: AVPlayerItem?
        let expires = ContinuousClock.now + .seconds(45)
    }
    private var upcoming: Upcoming?
    private var upcomingTask: Task<Void, Never>?

    private func cancelUpcoming() {
        upcomingTask?.cancel()
        upcomingTask = nil
        if let queue = player as? AVQueuePlayer, let item = upcoming?.item,
           queue.items().contains(where: { $0 === item }), item !== queue.currentItem {
            queue.remove(item)
        }
        upcoming = nil
    }

    static func canWarmNext(_ state: PlaybackSnapshot, likelyToKeepUp: Bool) -> Bool {
        guard state.state == .playing, !state.isLive, let duration = state.duration,
              let position = state.position, (0...30).contains(duration - position),
              (state.preparationSpeed ?? 1) >= 1 else { return false }
        if state.preparedRanges == nil && likelyToKeepUp { return true }
        return PlaybackPolicy.readyRanges(state).contains {
            $0.start <= position && $0.end >= min(duration - 0.25, position + 10)
        }
    }

    private func warmNextIfNeeded() {
        guard let queue, !ended else { return }
        guard !loadInProgress, !probing, !probeRestoring, pendingSeek == nil, enhancementJob == nil,
              playbackOutputAvailable, Self.canWarmNext(snapshot, likelyToKeepUp: mediaItem?.isPlaybackLikelyToKeepUp == true)
        else { cancelUpcoming(); return }
        guard upcomingTask == nil,
              queue.repeatMode != .one, let index = queue.playable(1), index != queue.currentIndex,
              let url = queue.entries[index].url, ["file", "http", "https"].contains(url.scheme),
              MediaHistoryStore.redactedSource(url) == url else { return }
        let resolver = resolveCandidates
        upcomingTask = Task(priority: .utility) { [weak self] in
            guard let candidates = try? await resolver(url), !Task.isCancelled, let self,
                  let source = try? MediaSelector.select(candidates, policy: self.conversionPolicy,
                                                         preferQuality: self.preferQuality),
                  !source.isLive, source.headers.isEmpty else { return }
            var asset: AVURLAsset?
            if source.url == url, !source.needsPreparationPipeline, source.hlsVariant == nil {
                let direct = AVURLAsset(url: url)
                guard (try? await direct.load(.isPlayable)) == true,
                      (try? await direct.load(.duration).seconds.isFinite) == true else { return }
                asset = direct
            }
            guard !Task.isCancelled else { return }
            self.upcoming = Upcoming(index: index, url: url, candidates: candidates, asset: asset)
            guard let asset, let player = self.player as? AVQueuePlayer,
                  let current = self.mediaItem, player.currentItem === current else { return }
            let next = self.makePlayerItem(asset)
            if player.canInsert(next, after: current) {
                self.upcoming?.item = next
                player.insert(next, after: current)
            }
        }
    }

    @Published private var queue: QueueState? {
        didSet {
            queueSnapshot = queue.map { queue in
                PlaybackQueueSnapshot(title: queue.title, currentIndex: queue.currentIndex,
                    items: queue.entries.indices.map { index in
                        QueueItemSnapshot(title: queue.entries[index].title,
                            state: index == queue.currentIndex ? .current : (queue.skipped.contains(index) ? .skipped : .pending))
                    }, truncated: queue.truncated, hasPrevious: queue.hasPrevious, hasNext: queue.hasNext)
            }
        }
    }
    private var queueDirection = 1
    private var queueAttemptsRemaining = 0
    private var playWhenReady = false
    private var waitsForAutoplayReceiver = false
    static let autoplayVideosKey = "autoplayVideos"
    @Published private(set) var autoplayVideos: Bool
    private let playbackDefaults: UserDefaults
    private var pendingAutoplaySeek = false
    private var autoplayRouteTask: Task<Void, Never>?
    private var autoplayRouteDeadline: ContinuousClock.Instant?
    private var replacementPlayTask: Task<Void, Never>?
    private var replacingReceiverItem = false
    private var keepReceiverOnFailure = false
    private var pendingInitialSeek = false
    private var pendingResumePosition: Double?
    // A receiver chosen in the system picker sets the active route before the
    // picker reports that it finished presenting. Allow a bounded window for
    // the selected route to become active before ending a muted negotiation.
    private static let pickerDismissalGrace: Double = 12
    private static let pickerOpenProbeTimeout: Double = 30
    private static let routeProbeTimeout: Double = 12

    init(player: AVPlayer = AVQueuePlayer(),
         networkLibrary: NetworkLibraryModel? = nil,
         showReceiverWaitingScreen: Bool? = nil,
         waitingScreenURL: @escaping () -> URL? = { Bundle.main.url(forResource: "WaitingScreen", withExtension: nil) },
         resolveSource: (@Sendable (URL) async throws -> ResolvedSource)? = nil,
         resolveCandidates: (@Sendable (URL) async throws -> [MediaCandidate])? = nil,
         inspectVideoEvidence: @escaping @Sendable (URL) async -> Bool = { await HLSVideoEvidence.hasVideo(at: $0) },
         inspectStreamingVideo: @escaping @Sendable (URL) async -> StreamingVideoCharacteristics? = { await HLSVideoEvidence.inspectTransportVideo(at: $0) },
         inspectFirstLiveInput: Bool = false,
         enableCompatibilityFallback: Bool = true,
         makePlayerItem: @escaping @MainActor (AVURLAsset) -> AVPlayerItem = { AVPlayerItem(asset: $0) },
         checkHTTPAuthentication: (@MainActor @Sendable (URL, HTTPLoginCredentials?) async throws -> HTTPLoginChallenge?)? = nil,
         loadIPTVCatalog: @escaping @Sendable (URL) async throws -> IPTVCatalog = { try await IPTVCatalogLoader.load($0) },
         historyStore: MediaHistoryStore? = nil,
         videoPlaylistStore: VideoPlaylistStore? = nil,
         allowVideoConversion: Bool? = nil,
         preferQuality: Bool? = nil,
         playbackDefaults: UserDefaults = .standard,
         playbackLog: PlaybackLog? = nil,
         xtreamCatalogStore: XtreamCatalogStore = .shared,
         xtreamCatalogDefaults: UserDefaults = .standard,
         resolvePlaylist: @escaping @Sendable (URL) async throws -> ResolvedPlaylist = {
        try await SourceResolver(sessions: WebsiteCookiePreference.current()).resolvePlaylist($0)
    }, prepareSource: (@Sendable (ResolvedSource) async throws -> PreparedMedia)? = {
        try await MediaPreparer(preferences: .current()).prepare($0)
    }, afterPlaybackBehavior: @escaping @MainActor () -> AfterPlaybackBehavior = {
        guard let raw = UserDefaults.standard.string(forKey: "afterPlaybackBehavior") else { return .keepConnected }
        return AfterPlaybackBehavior(rawValue: raw) ?? .keepConnected
    }, integratesWithSystemPlayback: Bool = true) {
        self.networkLibrary = networkLibrary ?? NetworkLibraryModel()
        self.player = player
        self.playbackDefaults = playbackDefaults
        self.playbackLog = playbackLog ?? PlaybackLog()
        self.playbackLogEnabled = playbackDefaults.bool(forKey: PlaybackLog.preferenceKey)
        self.autoplayVideos = playbackDefaults.bool(forKey: Self.autoplayVideosKey)
        self.integratesWithSystemPlayback = integratesWithSystemPlayback
        self.inspectVideoEvidence = inspectVideoEvidence
        self.inspectStreamingVideo = inspectStreamingVideo
        self.inspectFirstLiveInput = inspectFirstLiveInput
        self.enableCompatibilityFallback = enableCompatibilityFallback
        #if DEBUG
        self.inspectFirstLiveInput = inspectFirstLiveInput
            || ProcessInfo.processInfo.environment["AIRTHROW_DIAGNOSE_FIRST_LIVE_INPUT"] == "1"
        #endif
        self.makePlayerItem = makePlayerItem
        self.xtreamCatalogStore = xtreamCatalogStore
        self.xtreamCatalogDefaults = xtreamCatalogDefaults
        self.saveXtreamCatalogs = xtreamCatalogDefaults.bool(forKey: XtreamCatalogStore.preferenceKey)
        self.videoPlaylistStore = videoPlaylistStore ?? VideoPlaylistStore(defaults: historyStore == nil && resolveSource == nil && resolveCandidates == nil ? .standard : nil)
        self.videoPlaylists = self.videoPlaylistStore.playlists
        self.historyStore = historyStore ?? MediaHistoryStore(defaults: resolveSource == nil && resolveCandidates == nil ? .standard : nil,
                                                             retainedEntryIDs: self.videoPlaylistStore.retainedHistoryIDs)
        self.historyStore.retainPlaylistEntries(self.videoPlaylistStore.retainedHistoryIDs)
        self.history = self.historyStore.entries
        if self.historyStore.isReadOnly { self.notice = "History is read-only. Your saved data has been preserved." }
        self.loadIPTVCatalog = loadIPTVCatalog
        // Injected resolvers in offline checks keep their original contract.
        if let checkHTTPAuthentication { self.checkHTTPAuthentication = checkHTTPAuthentication }
        else if resolveCandidates == nil && resolveSource == nil {
            self.checkHTTPAuthentication = { try await HTTPAuthentication.challenge(for: $0, credentials: $1) }
        } else { self.checkHTTPAuthentication = nil }
        self.showReceiverWaitingScreen = showReceiverWaitingScreen ?? UserDefaults.standard.bool(forKey: "showReceiverWaitingScreen")
        self.waitingScreenURL = waitingScreenURL
        if let resolveCandidates { self.resolveCandidates = resolveCandidates }
        else if let resolveSource {
            self.resolveCandidates = { [MediaCandidate(source: try await resolveSource($0))] }
        } else { self.resolveCandidates = { try await SourceResolver(sessions: WebsiteCookiePreference.current()).candidates(for: $0) } }
        self.allowVideoConversion = allowVideoConversion ?? (ConversionPolicy.current() == .allowVideo)
        self.preferQuality = preferQuality ?? UserDefaults.standard.bool(forKey: "preferHigherQuality")
        self.resolvePlaylist = resolvePlaylist
        self.prepareSource = prepareSource
        self.afterPlaybackBehavior = afterPlaybackBehavior
        observePlayer()
        if integratesWithSystemPlayback {
            installRemoteCommands()
            updateNowPlaying()
        }
        self.playbackLog.onFailure = { [weak self] in
            guard let self else { return }
            self.playbackLogEnabled = false
            self.playbackLogFailed = true
            self.playbackDefaults.set(false, forKey: PlaybackLog.preferenceKey)
            self.updatePlaybackLogTimer()
        }
        self.playbackLog.setEnabled(playbackLogEnabled)
        updatePlaybackLogTimer()
    }

    private func observePlayer() {
        // Only the controller may advance after checking the route and recording completion.
        if player is AVQueuePlayer { player.actionAtItemEnd = .pause }
        player.allowsExternalPlayback = integratesWithSystemPlayback && !localDebugPlayback
        player.isMuted = true
        observations = [
            refreshOnChange(of: player, \.status),
            refreshOnChange(of: player, \.isExternalPlaybackActive),
            refreshOnChange(of: player, \.timeControlStatus),
            refreshOnChange(of: player, \.rate)
        ]
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    private func detachPlayer() {
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        observations.removeAll()
    }

    private func recoverFailedPlayer() {
        let wasWaiting = waitingScreen.isActive
        cancelUpcoming()
        detachPlayer()
        waitingScreen.stop()
        player.isMuted = true
        player.pause()
        player.replaceCurrentItem(with: nil)
        player = AVQueuePlayer()
        waitingScreen = makeWaitingScreen()
        (debugWindow?.contentView as? AVPlayerView)?.player = player
        observePlayer()
        if wasWaiting { waitingScreen.start(); return }
        guard mediaItem != nil, failure == nil else { refresh(); return }
        guard !recoveredPlayer else {
            fail(.playbackInterrupted, message: "The player failed again. Reload the video.", advancingQueue: false)
            return
        }
        recoveredPlayer = true
        reloadCurrentDelivery()
    }

    static func needsNewDelivery(bound: String, current: String?) -> Bool {
        guard !bound.hasPrefix("127."), let current else { return false }
        return bound != current
    }

    private func monitorDelivery(_ url: URL) {
        guard integratesWithSystemPlayback, let bound = url.host, !bound.hasPrefix("127."),
              preparedMedia != nil || variantMediaRelay != nil || authenticatedMedia != nil
                || sharePlayback?.diagnostics != nil else { return }
        let monitor = NWPathMonitor()
        deliveryMonitor = monitor
        let id = generation
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.generation == id, self.deliveryMonitor != nil else { return }
                self.deliveryUpdate?.cancel()
                guard available else { return }
                self.deliveryUpdate = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .milliseconds(750))
                        let address = try MediaHTTPServer.localAddress()
                        guard let self, self.generation == id, self.mediaItem != nil,
                              Self.needsNewDelivery(bound: bound, current: address) else { return }
                        if let relay = self.authenticatedMedia {
                            let replacement = try await relay.replacement(on: address)
                            guard !Task.isCancelled, self.generation == id, self.authenticatedMedia === relay else {
                                replacement.stop(); return
                            }
                            self.authenticatedMedia = replacement
                            relay.stop()
                        }
                        // Only WebDAV relays depend on the address. Keep temporary copies.
                        if self.sharePlayback?.diagnostics != nil {
                            self.sharePlayback?.stop()
                            self.sharePlayback = nil
                        }
                        self.reloadCurrentDelivery()
                    } catch is CancellationError {} catch {
                        guard let self, self.generation == id, !Task.isCancelled else { return }
                        self.notice = "The network changed. Reconnect and reload the video."
                    }
                }
            }
        }
        monitor.start(queue: .main)
    }

    private func stopDeliveryMonitor() {
        deliveryMonitor?.cancel()
        deliveryMonitor = nil
        deliveryUpdate?.cancel()
        deliveryUpdate = nil
    }

    private func reloadCurrentDelivery() {
        guard let url = originalSourceURL, var preferences = loadPreferences else {
            fail(.playbackInterrupted, advancingQueue: false)
            return
        }
        if !snapshot.isLive {
            preferences.resumePosition = pendingSeek ?? pendingResumePosition ?? snapshot.position
            preferences.resumeDuration = snapshot.duration
        }
        startLoad(url, retry: true, preservingQueue: queue != nil,
                  autoplay: playWhenReady || playbackRequested, titleOverride: title,
                  sourceChoice: sourceChoice, preferences: preferences)
    }

    /// A nil generation refreshes for the player's whole lifetime; otherwise only while that load is current.
    private func refreshOnChange<Object: NSObject, Value>(of object: Object, _ keyPath: KeyPath<Object, Value>,
                                                          generation id: UUID? = nil) -> NSKeyValueObservation {
        object.observe(keyPath, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, id == nil || self.generation == id else { return }
                self.refresh()
            }
        }
    }

    func setAutoplayVideos(_ enabled: Bool) {
        autoplayVideos = enabled
        playbackDefaults.set(enabled, forKey: Self.autoplayVideosKey)
    }

    func load(_ input: String, autoplay: Bool? = nil) throws {
        let url = try MediaInput.source(input)
        sourceInput = input
        loadSource(url, autoplay: autoplay)
    }

    /// Appends a source after the current item. Playback keeps running.
    /// An M3U playlist joins the library instead of the playback queue.
    func enqueue(_ input: String) throws {
        let url = try MediaInput.source(input)
        sourceInput = input
        if IPTVPlaylist.isCatalogSource(url) {
            importIPTV(url: url)
            return
        }
        let entry = PlaylistEntry(url: url, title: Self.queueTitle(for: url))
        if queue != nil {
            queue?.append(entry)
        } else {
            guard snapshot.state != .idle, let current = originalSourceURL else {
                loadSource(url, autoplay: true)
                return
            }
            let currentTitle = title == "No video loaded" ? Self.queueTitle(for: current) : title
            let currentEntry = PlaylistEntry(url: current, title: currentTitle)
            self.queue = QueueState(title: "Queue", entries: [currentEntry, entry],
                                     truncated: false, currentIndex: 0)
        }
        inspectorPage = .playlist
        notice = "Added to the queue. The video on the TV keeps playing."
        refresh()
    }

    private static func queueTitle(for url: URL) -> String {
        url.isFileURL ? url.deletingPathExtension().lastPathComponent : (url.host ?? "Video")
    }

    private func loadSource(_ url: URL, autoplay: Bool? = nil) {
        cancelIPTVImport()
        inspectorPage = .history
        // Explicit handoffs retain their receiver-at-receipt contract. Ordinary
        // selections follow the preference and can wait for a chosen receiver.
        let shouldPlay = autoplay.map { $0 && playbackOutputAvailable } ?? autoplayVideos
        let waitForReceiver = autoplay == nil && shouldPlay && !playbackOutputAvailable
        if IPTVPlaylist.isCatalogSource(url) {
            importIPTV(url: url, hlsAutoplay: shouldPlay, waitForReceiver: waitForReceiver)
            return
        }
        if SourceResolver.playlistPage(url) != nil {
            startPlaylistLoad(url, autoplay: shouldPlay, waitForReceiver: waitForReceiver)
        } else {
            let preferences = SourceResolver.youtubeStartSeconds(url).map { seconds in
                LoadPreferences(conversion: conversionPolicy, preferQuality: preferQuality,
                                enhancement: .original, upscaler: videoUpscaler, followsUpscalerRanking: false,
                                enhancementOutput4K: enhancementOutput4K,
                                pinnedSourceID: nil, subtitle: nil, resumePosition: seconds)
            }
            startLoad(url, autoplay: shouldPlay, waitForReceiver: waitForReceiver,
                      preferences: preferences, recordHistory: true)
        }
        if autoplay == true && !shouldPlay {
            notice = "Video will load paused. Choose a receiver using AirPlay, then press Play."
        }
    }

    func loadShare(_ reference: URL, title: String, download: Bool = false) {
        sourceInput = ""
        startLoad(reference, autoplay: autoplayVideos, waitForReceiver: autoplayVideos && !playbackOutputAvailable,
                  titleOverride: title, recordHistory: true, allowShareDownload: download)
    }

    func unmountShare(_ id: UUID) {
        if let source = originalSourceURL, source.scheme == "airthrow-share", let host = source.host,
           let current = UUID(uuidString: host), networkLibrary.relatedShares(for: id).contains(current) { stop() }
        Task { await networkLibrary.unmount(id) }
    }

    func enqueueShare(_ reference: URL, title: String) {
        let entry = PlaylistEntry(url: reference, title: title)
        if queue != nil {
            queue?.append(entry)
        } else if let current = originalSourceURL, snapshot.state != .idle {
            self.queue = QueueState(title: "Queue", entries: [PlaylistEntry(url: current, title: self.title), entry],
                                   truncated: false, currentIndex: 0)
        } else { loadShare(reference, title: title); return }
        refresh()
    }

    func importIPTV(_ input: String) throws {
        sourceInput = input
        importIPTV(url: try MediaInput.source(input))
    }

    func selectHistoryEntry(_ id: UUID) throws {
        guard let entry = history.first(where: { $0.id == id }) else { return }
        let source = try historyStore.source(for: entry)
        // History loads its stored source internally; it is not a new draft
        // for the editable field, particularly for credential-bearing sources.
        sourceInput = ""
        if source.scheme == "airthrow-share" {
            loadShare(source, title: entry.title)
        } else if entry.kind == .xtream {
            if let library = xtreamLibrary, library.source == source {
                cancelIPTVImport()
                historyStore.markOpened(id); history = historyStore.entries
                selectedXtreamSection = library.section
                inspectorPage = .xtream
                if library.listing.items.isEmpty && !library.loading { library.browse(library.section, categoryID: library.categoryID) }
            } else { try connectXtream(source, historyEntryID: id) }
        } else if entry.kind == .iptv {
            if let existing = iptvPlaylists.first(where: { $0.source == source }) {
                cancelIPTVImport()
                historyStore.markOpened(id); history = historyStore.entries
                selectedIPTVPlaylistID = existing.id
                inspectorPage = .channels
            } else { importIPTV(url: source) }
        } else { loadSource(source) }
    }

    func removeHistoryEntry(_ id: UUID) {
        guard historyEditingAvailable else { return }
        if history.first(where: { $0.id == id })?.kind == .xtream { cancelIPTVImport() }
        historyStore.remove(id); publishHistoryChange()
        iptvPlaylists.removeAll { $0.historyEntryID == id }
        if !iptvPlaylists.contains(where: { $0.id == selectedIPTVPlaylistID }) {
            selectedIPTVPlaylistID = nil; selectedIPTVChannelID = nil
        }
        if xtreamLibrary?.id == id {
            cancelIPTVImport()
            xtreamLibrary?.cancelLoading(); xtreamLibrary?.back()
            xtreamLibrary = nil
            inspectorPage = .channels
        }
    }
    func toggleHistoryPin(_ id: UUID) {
        guard historyEditingAvailable else { return }
        historyStore.togglePin(id); history = historyStore.entries
    }
    private var historyEditingAvailable: Bool {
        guard !historyStore.isReadOnly else {
            notice = "History is read-only because saved data could not be read. Your data has been preserved."
            return false
        }
        return true
    }
    var recentPlaybackHistory: [MediaHistoryEntry] { history.filter { $0.kind == .video || $0.kind == .playlist } }

    func clearHistory() {
        guard historyEditingAvailable else { return }
        historyStore.clearPlaybackHistory()
        publishHistoryChange()
        let retained = videoPlaylistStore.historyIDs
        if historyStore.storageError == nil, recentPlaybackHistory.contains(where: { retained.contains($0.id) }) {
            notice = "Saved playlist videos remain in History. Remove a video individually to make its playlist references unavailable."
        }
    }
    @discardableResult
    func createVideoPlaylist(name: String, savingQueue: Bool = false) throws -> UUID {
        defer { historyStore.retainPlaylistEntries(videoPlaylistStore.retainedHistoryIDs); publishHistoryChange() }
        let queueEntries = savingQueue ? try queueEntriesForSaving() : []
        try videoPlaylistStore.validateCreate(name: name, entries: playlistReferences(for: queueEntries))
        let entries = try savedPlaylistEntries(queueEntries)
        let id = try videoPlaylistStore.create(name: name, entries: entries)
        videoPlaylists = videoPlaylistStore.playlists
        return id
    }
    func renameVideoPlaylist(_ id: UUID, name: String) throws {
        try videoPlaylistStore.rename(id, name: name); publishVideoPlaylists()
    }
    func deleteVideoPlaylist(_ id: UUID) throws {
        try videoPlaylistStore.remove(id); publishVideoPlaylists()
    }
    func addHistoryVideo(_ historyID: UUID, to playlistID: UUID) throws {
        guard let entry = history.first(where: { $0.id == historyID && $0.kind == .video }) else {
            throw AppFailure(.invalidRequest, "This video is no longer available in History.")
        }
        try videoPlaylistStore.append([VideoPlaylist.Entry(historyID: entry.id, title: entry.title)], to: playlistID)
        publishVideoPlaylists()
    }
    func addVideo(_ input: String, to playlistID: UUID) throws {
        let source = try MediaInput.source(input)
        guard !IPTVPlaylist.isCatalogSource(source), SourceResolver.playlistPage(source) == nil else {
            throw AppFailure(.invalidRequest, "Add a single video here. Channel connections belong in Sources.")
        }
        defer { historyStore.retainPlaylistEntries(videoPlaylistStore.retainedHistoryIDs); publishHistoryChange() }
        let queued = [PlaylistEntry(url: source, title: Self.queueTitle(for: source))]
        try videoPlaylistStore.validateAppend(playlistReferences(for: queued), to: playlistID)
        try videoPlaylistStore.append(savedPlaylistEntries(queued), to: playlistID)
        publishVideoPlaylists()
    }
    func appendQueue(toVideoPlaylist id: UUID) throws {
        defer { historyStore.retainPlaylistEntries(videoPlaylistStore.retainedHistoryIDs); publishHistoryChange() }
        let queued = try queueEntriesForSaving()
        try videoPlaylistStore.validateAppend(playlistReferences(for: queued), to: id)
        try videoPlaylistStore.append(savedPlaylistEntries(queued), to: id); publishVideoPlaylists()
    }
    func removeVideoPlaylistEntry(_ entryID: UUID, from id: UUID) throws {
        try videoPlaylistStore.removeEntry(entryID, from: id); publishVideoPlaylists()
    }
    func moveVideoPlaylistEntries(in id: UUID, from offsets: IndexSet, to destination: Int) throws {
        try videoPlaylistStore.moveEntries(in: id, from: offsets, to: destination); publishVideoPlaylists()
    }
    func videoPlaylistEntryAvailable(_ entry: VideoPlaylist.Entry) -> Bool {
        history.contains { $0.id == entry.historyID && $0.kind == .video }
    }
    func loadVideoPlaylist(_ id: UUID, startingAt entryID: UUID? = nil, play: Bool = false) throws {
        guard let playlist = videoPlaylists.first(where: { $0.id == id }), !playlist.entries.isEmpty else {
            throw AppFailure(.invalidRequest, "Add a video to this playlist first.")
        }
        let entries = playlist.entries.map { saved -> PlaylistEntry in
            guard let entry = history.first(where: { $0.id == saved.historyID && $0.kind == .video }),
                  let source = try? historyStore.source(for: entry) else {
                return PlaylistEntry(url: nil, title: saved.title, unavailableReason: "Source unavailable")
            }
            return PlaylistEntry(url: source, title: saved.title)
        }
        let index: Int
        if let entryID {
            guard let found = playlist.entries.firstIndex(where: { $0.id == entryID }), entries[found].url != nil else {
                throw AppFailure(.invalidRequest, "This video is unavailable. Add it again from its source.")
            }
            index = found
        } else {
            guard let found = entries.firstIndex(where: { $0.url != nil }) else {
                throw AppFailure(.invalidRequest, "These videos are unavailable. Add them again from their sources.")
            }
            index = found
        }
        cancelIPTVImport()
        sourceInput = ""
        queue = QueueState(title: playlist.name, entries: entries, truncated: false, currentIndex: index,
                           skipped: Set(entries.indices.filter { entries[$0].url == nil }))
        inspectorPage = .playlist
        let autoplay = play || autoplayVideos
        loadQueueItem(at: index, direction: 1, autoplay: autoplay,
                      waitForReceiver: autoplay && !playbackOutputAvailable)
    }
    private func queueEntriesForSaving() throws -> [PlaylistEntry] {
        let entries = queue?.entries ?? originalSourceURL.map { [PlaylistEntry(url: $0, title: title)] } ?? []
        guard !entries.isEmpty, entries.count <= VideoPlaylistStore.maximumEntries else {
            throw AppFailure(.invalidRequest, "Load a queue with up to 100 videos before saving it.")
        }
        return entries
    }
    private func playlistReferences(for queued: [PlaylistEntry]) -> [VideoPlaylist.Entry] {
        queued.map { entry in
            VideoPlaylist.Entry(historyID: UUID(), title: entry.url.map { MediaHistoryStore.playlistTitle(entry.title, source: $0) } ?? entry.title)
        }
    }
    private func savedPlaylistEntries(_ queued: [PlaylistEntry]) throws -> [VideoPlaylist.Entry] {
        let saved = try historyStore.recordPlaylistVideos(queued.compactMap { entry in
            entry.url.map { (url: $0, title: entry.title) }
        })
        var index = 0
        return queued.map { entry in
            guard entry.url != nil else { return VideoPlaylist.Entry(historyID: UUID(), title: entry.title) }
            defer { index += 1 }
            return VideoPlaylist.Entry(historyID: saved[index].id, title: saved[index].title)
        }
    }
    private func publishVideoPlaylists() {
        historyStore.retainPlaylistEntries(videoPlaylistStore.retainedHistoryIDs)
        videoPlaylists = videoPlaylistStore.playlists
    }

    private func recordHistory(_ url: URL, title: String, kind: MediaHistoryEntry.Kind) {
        let id = historyStore.record(url, title: title, kind: kind)
        if kind == .video {
            playbackHistoryID = id
            if !loadingLiveChannel, selectedSource?.isLive != true,
               let duration = preparedMedia?.sourceDuration ?? mediaItem.flatMap({ finite($0.duration.seconds) }),
               pendingResumePosition == nil, let entry = historyStore.entries.first(where: { $0.id == id }),
               let position = MediaHistoryEntry.resumePosition(entry.playbackPosition, duration: duration) {
                pendingResumePosition = position
                loadPreferences?.resumePosition = position
                loadPreferences?.resumeDuration = duration
            }
        }
        publishHistoryChange()
    }

    private func checkpointHistory(force: Bool = false, completed: Bool = false) {
        guard let id = playbackHistoryID else { return }
        let isLive = loadingLiveChannel || snapshot.isLive || selectedSource?.isLive == true
        guard isLive || completed || (hasPlayed && !loadInProgress && failure == nil
            && !probing && !probeRestoring && !probeRestoreFailed && pendingSeek == nil && pendingResumePosition == nil) else { return }
        let now = ContinuousClock.now
        guard force || lastHistoryCheckpoint.map({ $0.duration(to: now) >= .seconds(10) }) != false else { return }
        lastHistoryCheckpoint = now
        let duration = preparedMedia?.sourceDuration ?? mediaItem.flatMap { finite($0.duration.seconds) }
        let position = completed || ended ? nil : finite(player.currentTime().seconds)
        if historyStore.updatePlayback(id, position: position, duration: duration, isLive: isLive) {
            history = historyStore.entries
        }
    }
    /// For operations that can write or delete Keychain credentials.
    private func publishHistoryChange() {
        history = historyStore.entries
        if let error = historyStore.storageError { notice = error }
    }

    func connectXtream(_ source: URL, historyEntryID: UUID? = nil, reportInSheet: Bool = false,
                       name: String? = nil, section: XtreamSection = .live) throws {
        let account = try XtreamAccount(source: source)
        let cleanName = Self.playlistName(name)
        cancelIPTVImport()
        let id = iptvImportID
        iptvImporting = true; iptvImportError = nil
        if reportInSheet { xtreamSigningIn = true; xtreamSignInError = nil }
        // Leave playback and the previous working catalog mounted while signing in.
        iptvImportTask = Task { [weak self] in
            do {
                let client = XtreamClient(account: account)
                let info = try await client.authenticate()
                guard !Task.isCancelled, let self, self.iptvImportID == id else { return }
                self.xtreamLibrary?.cancelLoading(); self.xtreamLibrary?.back()
                let entryID: UUID?
                if let historyEntryID {
                    self.historyStore.markOpened(historyEntryID)
                    entryID = historyEntryID
                } else {
                    entryID = self.historyStore.record(account.source,
                        title: cleanName ?? "Xtream playlist", kind: .xtream,
                        preservingExistingTitle: cleanName == nil)
                }
                self.publishHistoryChange()
                let title = self.history.first(where: { $0.id == entryID })?.title ?? cleanName ?? "Xtream playlist"
                let library = XtreamLibrary(client: client, accountInfo: info, catalogStore: self.xtreamCatalogStore,
                                            id: entryID ?? UUID(), title: title)
                self.xtreamLibrary = library
                self.selectedXtreamSection = section
                self.inspectorPage = .xtream
                self.iptvImporting = false; self.iptvImportTask = nil
                self.xtreamSigningIn = false
                library.browse(section)
            } catch {
                guard !Task.isCancelled, let self, self.iptvImportID == id else { return }
                self.iptvImporting = false; self.iptvImportTask = nil
                self.xtreamSigningIn = false
                let message = XtreamFailure.message(for: error)
                if reportInSheet { self.xtreamSignInError = message }
                else { self.iptvImportError = message }
            }
        }
    }

    /// Leave AppKit's list-selection callback before asking Keychain to show UI.
    /// Both the sidebar and playlist overview enter through this user action.
    func openXtreamPlaylist(_ id: UUID, section: XtreamSection) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            do { try self.selectXtreamPlaylist(id, section: section) }
            catch { self.displayError(error) }
        }
    }

    func selectXtreamPlaylist(_ id: UUID, section: XtreamSection) throws {
        if let library = xtreamLibrary, library.id == id {
            cancelIPTVImport()
            selectedXtreamSection = section
            inspectorPage = .xtream
            library.switchSection(section)
            return
        }
        guard let entry = savedXtreamPlaylists.first(where: { $0.id == id }) else { return }
        try connectXtream(historyStore.source(for: entry), historyEntryID: id, section: section)
    }

    func selectXtreamSection(_ section: XtreamSection) {
        guard let library = xtreamLibrary else { return }
        selectedXtreamSection = section
        library.switchSection(section)
    }

    func playlistConnectionDraft(kind: PlaylistConnectionDraft.Kind, id: UUID? = nil) -> PlaylistConnectionDraft {
        var draft = PlaylistConnectionDraft(kind: kind)
        guard let id else { return draft }
        let playlist = kind == .m3u ? iptvPlaylists.first(where: { $0.id == id }) : nil
        let entry = history.first(where: { $0.id == (playlist?.historyEntryID ?? id) })
        draft.existingID = entry?.id
        draft.libraryID = playlist?.id
        draft.name = playlist?.title ?? entry?.title ?? xtreamLibrary?.title ?? ""
        if let source = entry?.url ?? playlist.map({ MediaHistoryStore.redactedSource($0.source) }) {
            if kind == .xtream {
                var parts = URLComponents(url: source, resolvingAgainstBaseURL: false)!
                draft.format = parts.queryItems?.first(where: { $0.name == "output" })?.value == "ts" ? .transportStream : .hls
                parts.query = nil; parts.fragment = nil
                parts.path = source.deletingLastPathComponent().path
                draft.address = parts.url?.absoluteString ?? ""
            } else { draft.address = source.absoluteString }
        }
        draft.originalAddress = draft.address
        return draft
    }

    func savePlaylistConnection(_ draft: PlaylistConnectionDraft, username: String, password: String,
                                storage: CredentialStorageChoice) async throws {
        guard historyEditingAvailable else { throw AppFailure(.invalidRequest, notice ?? "History is read-only.") }
        guard let name = Self.playlistName(draft.name) else { throw AppFailure(.invalidRequest, "Enter a name for this source.") }
        let source: URL
        if storage == .keep {
            guard let id = draft.existingID, let entry = history.first(where: { $0.id == id }),
                  draft.address == draft.originalAddress else {
                throw AppFailure(.invalidRequest, "Choose how to store the new credentials when changing the address.")
            }
            // A label-only edit does not retrieve secrets or contact the server.
            historyStore.rename(id, title: name); publishHistoryChange()
            if draft.kind == .xtream { renameXtreamPlaylist(id, name: name) }
            else if let libraryID = draft.libraryID { renameIPTVPlaylist(libraryID, name: name) }
            _ = entry
            return
        } else if draft.kind == .xtream {
            source = try XtreamPlaylist.url(server: draft.address, username: username, password: password, format: draft.format)
        } else {
            let url = try MediaInput.source(draft.address)
            var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            if !username.isEmpty || !password.isEmpty {
                if url.lastPathComponent == "get.php" {
                    var query = parts.queryItems ?? []
                    query.removeAll { ["username", "password"].contains($0.name.lowercased()) }
                    query += [URLQueryItem(name: "username", value: username), URLQueryItem(name: "password", value: password)]
                    parts.queryItems = query
                    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
                } else { parts.user = username; parts.password = password }
            }
            guard let url = parts.url else { throw AppFailure(.invalidRequest, "Check the playlist address.") }
            source = url
        }
        cancelIPTVImport()
        if draft.kind == .xtream {
            let client = XtreamClient(account: try XtreamAccount(source: source))
            let info = try await client.authenticate()
            try Task.checkCancellation()
            guard let id = historyStore.record(source, title: name, kind: .xtream, replacing: draft.existingID,
                                               rememberCredentials: storage == .keychain) else {
                throw AppFailure(.invalidRequest, historyStore.storageError ?? "Could not save this source.")
            }
            publishHistoryChange()
            xtreamLibrary?.cancelLoading()
            xtreamLibrary = XtreamLibrary(client: client, accountInfo: info, catalogStore: xtreamCatalogStore, id: id, title: name)
            selectedXtreamSection = .live; inspectorPage = .xtream
            xtreamLibrary?.browse(.live)
        } else {
            let catalog = try await loadIPTVCatalog(source)
            try Task.checkCancellation()
            guard let id = historyStore.record(source, title: name, kind: .iptv, replacing: draft.existingID,
                                               rememberCredentials: storage == .keychain) else {
                throw AppFailure(.invalidRequest, historyStore.storageError ?? "Could not save this source.")
            }
            publishHistoryChange()
            let entry = IPTVLibraryPlaylist(id: draft.libraryID ?? UUID(), source: source, title: name, catalog: catalog, historyEntryID: id)
            if let index = iptvPlaylists.firstIndex(where: { $0.id == entry.id }) { iptvPlaylists[index] = entry }
            else { iptvPlaylists.append(entry) }
            selectedIPTVPlaylistID = entry.id; selectedIPTVChannelID = nil; inspectorPage = .channels
        }
    }

    func renameIPTVPlaylist(_ id: UUID, name: String) {
        guard historyEditingAvailable else { return }
        guard let name = Self.playlistName(name), let index = iptvPlaylists.firstIndex(where: { $0.id == id }) else { return }
        iptvPlaylists[index].title = name
        if let entry = history.first(where: { $0.id == iptvPlaylists[index].historyEntryID }) {
            historyStore.rename(entry.id, title: name)
            publishHistoryChange()
        }
    }

    func renameXtreamPlaylist(_ id: UUID, name: String) {
        guard historyEditingAvailable else { return }
        guard let name = Self.playlistName(name) else { return }
        historyStore.rename(id, title: name)
        history = historyStore.entries
        if let library = xtreamLibrary, library.id == id {
            library.title = history.first(where: { $0.id == id })?.title ?? name
        }
    }

    private static func playlistName(_ name: String?) -> String? {
        guard let name else { return nil }
        let clean = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(200))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    func clearXtreamSignInError() { xtreamSignInError = nil }

    func setSaveXtreamCatalogs(_ enabled: Bool) {
        saveXtreamCatalogs = enabled
        xtreamCatalogDefaults.set(enabled, forKey: XtreamCatalogStore.preferenceKey)
        let previous = catalogPersistenceTask, store = xtreamCatalogStore
        catalogPersistenceTask = Task { [weak self] in
            await previous?.value
            await store.setEnabled(enabled)
            if enabled, let self, self.saveXtreamCatalogs { await self.xtreamLibrary?.persistCatalogs() }
        }
    }

    func selectXtreamMedia(_ url: URL, title: String, isLive: Bool = false) throws {
        let url = try MediaInput.url(url.absoluteString)
        let autoplay = autoplayVideos || replacementAutoplay
        startLoad(url, autoplay: autoplay, waitForReceiver: autoplayVideos && !playbackOutputAvailable,
                  titleOverride: title, recordHistory: true, liveChannel: isLive)
        selectedIPTVChannelID = nil
    }

    private func importIPTV(url: URL, hlsAutoplay: Bool? = nil, waitForReceiver: Bool = false) {
        cancelIPTVImport()
        let id = iptvImportID
        let mediaGeneration = generation
        iptvImporting = true; iptvImportError = nil
        let loader = loadIPTVCatalog
        iptvImportTask = Task { [weak self] in
            do {
                let catalog = try await loader(url)
                guard !Task.isCancelled, let self, self.iptvImportID == id else { return }
                self.storeImportedCatalog(catalog, source: url)
                let historyID = self.historyStore.record(url, title: self.iptvPlaylists.first(where: { $0.source == url })?.title ?? catalog.title, kind: .iptv, preservingExistingTitle: true)
                self.publishHistoryChange()
                if let index = self.iptvPlaylists.firstIndex(where: { $0.source == url }) {
                    self.iptvPlaylists[index].historyEntryID = historyID
                    if let entry = self.history.first(where: { $0.id == historyID }) {
                        self.iptvPlaylists[index].title = entry.title
                    }
                }
                self.selectedIPTVChannelID = nil
                self.iptvImporting = false; self.iptvImportTask = nil
            } catch {
                guard !Task.isCancelled, let self, self.iptvImportID == id else { return }
                self.iptvImporting = false; self.iptvImportTask = nil
                if let hlsAutoplay, case IPTVCatalogFailure.hlsPlaylist = error {
                    guard self.generation == mediaGeneration else { return }
                    self.startLoad(url, autoplay: hlsAutoplay, waitForReceiver: waitForReceiver, recordHistory: true)
                    return
                }
                self.iptvImportError = IPTVCatalogFailure.message(for: error)
            }
        }
    }

    func cancelIPTVImport() {
        iptvImportID = UUID()
        iptvImportTask?.cancel(); iptvImportTask = nil
        iptvImporting = false; iptvImportError = nil
        xtreamSigningIn = false
        xtreamSignInError = nil
    }
    func clearIPTVImportError() { iptvImportError = nil }

    func showPlaylists() {
        selectedIPTVPlaylistID = nil
        inspectorPage = .channels
    }

    func selectIPTVPlaylist(_ id: UUID) {
        guard iptvPlaylists.contains(where: { $0.id == id }) else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                do { try self.selectHistoryEntry(id) }
                catch { self.displayError(error) }
            }
            return
        }
        selectedIPTVPlaylistID = id
        selectedIPTVChannelID = nil
        inspectorPage = .channels
    }

    func removeSelectedIPTVPlaylist() {
        guard let id = selectedIPTVPlaylistID else { return }
        iptvPlaylists.removeAll { $0.id == id }
        selectedIPTVPlaylistID = iptvPlaylists.last?.id
        selectedIPTVChannelID = nil
        if selectedIPTVPlaylistID == nil { inspectorPage = .history }
    }

    private func storeImportedCatalog(_ catalog: IPTVCatalog, source url: URL) {
        if let index = iptvPlaylists.firstIndex(where: { $0.source == url }) {
            var playlists = iptvPlaylists
            let id = playlists[index].id
            // Keep the user-facing label when refreshing the catalog.
            playlists[index].catalog = catalog
            iptvPlaylists = playlists
            selectedIPTVPlaylistID = id
        } else {
            let entry = IPTVLibraryPlaylist(id: UUID(), source: url, title: history.first(where: { $0.kind == .iptv && $0.url == url })?.title ?? catalog.title, catalog: catalog)
            iptvPlaylists.append(entry)
            selectedIPTVPlaylistID = entry.id
        }
        inspectorPage = .channels
    }

    func selectIPTVChannel(_ id: UUID) throws {
        guard let channel = iptvCatalog?.channels.first(where: { $0.id == id }) else {
            throw AppFailure(.invalidRequest, "This channel is no longer available. Choose a channel from the current playlist.")
        }
        let autoplay = autoplayVideos || replacementAutoplay
        startLoad(channel.url, autoplay: autoplay, waitForReceiver: autoplayVideos && !playbackOutputAvailable,
                  titleOverride: channel.name, recordHistory: true, liveChannel: true)
        selectedIPTVChannelID = id
    }

    private var replacementAutoplay: Bool {
        PlaybackPolicy.shouldAutoplayReplacement(pendingPlay: playWhenReady, playbackRequested: playbackRequested,
            external: playbackOutputAvailable, playing: player.rate > 0,
            recoveringReceiver: failure != nil && keepReceiverOnFailure)
    }

    private var conversionPolicy: ConversionPolicy { allowVideoConversion ? .allowVideo : .avoidVideo }


    /// Controls that require the installed item still wait for loading. Source
    /// and enhancement changes can cancel an in-flight load once discovery has
    /// supplied candidates; generation guards discard its late results.
    private var loadInProgress: Bool { loading || resolving || preparing }

    func setVideoConversionAllowed(_ allowed: Bool) {
        if !allowed { cancelEnhancement() }
        allowVideoConversion = allowed
        UserDefaults.standard.set(allowed, forKey: ConversionPolicy.preferenceKey)
        if !allowed, let url = originalSourceURL,
           videoEnhancement != .original || preparedMedia?.playbackPath == .videoConversion
            || selectedSource?.playbackPath == .videoConversion || loadInProgress {
            // Enabling the restriction also cancels an active or pending encode.
            startLoad(url, preservingQueue: queue != nil, titleOverride: title,
                      sourceChoice: sourceChoice, changingSource: true, enhancement: .original,
                      enhancementOutput4K: enhancementOutput4K)
            return
        }
        refresh()
    }

    func setShowReceiverWaitingScreen(_ enabled: Bool) {
        showReceiverWaitingScreen = enabled
        UserDefaults.standard.set(enabled, forKey: "showReceiverWaitingScreen")
        if !enabled { waitingScreen.stop() }
        refresh()
    }

    func setPreferQuality(_ enabled: Bool) {
        preferQuality = enabled
        UserDefaults.standard.set(enabled, forKey: "preferHigherQuality")
        refresh()
    }

    /// Choices reload freshly resolved URLs and preserve position, play intent and player/queue.
    /// An ID from an earlier source can never choose a different current item.
    func selectSource(_ optionID: String) throws {
        guard let url = originalSourceURL, !sourceCandidates.isEmpty else {
            throw AppFailure(.unsupportedOperation, "Wait for source discovery to finish.")
        }
        let candidateID: String?
        if optionID == "automatic" { candidateID = nil }
        else {
            guard let index = candidateIndex(forOptionID: optionID) else {
                throw AppFailure(.invalidRequest, "This source choice has expired. List sources again.")
            }
            candidateID = try loadableCandidateID(sourceCandidates[index])
        }
        startLoad(url, preservingQueue: queue != nil, titleOverride: title, sourceChoice: candidateID,
                  changingSource: true, enhancement: videoEnhancement,
                  enhancementOutput4K: enhancementOutput4K)
    }

    /// A video choice keeps the current language if the new paired video offers it.
    func selectVideo(_ optionID: String) throws {
        guard optionID != "automatic", let index = candidateIndex(forOptionID: optionID) else {
            try selectSource(optionID)
            return
        }
        let picked = sourceCandidates[index]
        guard picked.source.audio != nil, let language = preferredAudioLanguage else {
            try selectSource(optionID)
            return
        }
        let matching = sourceCandidates.indices.first { candidateIndex in
            let candidate = sourceCandidates[candidateIndex]
            return candidate.sharesVideo(with: picked) && candidate.audioLanguage == language
                && candidate.unavailableReason(for: conversionPolicy) == nil
        }
        try selectSource(sourceOptionID(matching ?? index))
    }

    private var preferredAudioLanguage: String? {
        if let selectedNativeAudioID {
            return selectedSource?.hlsAudioOptions.first(where: { $0.id == selectedNativeAudioID })?.language
        }
        if let language = selectedSource.flatMap({ Self.candidate(presenting: $0, in: sourceCandidates) })?.audioLanguage {
            return language
        }
        if let group = nativeAudioGroup, let item = mediaItem {
            return item.currentMediaSelection.selectedMediaOption(in: group)?.locale?.identifier
        }
        return nil
    }

    private func candidateIndex(forOptionID optionID: String?) -> Int? {
        sourceCandidates.indices.first { sourceOptionID($0) == optionID }
    }

    /// The identity to pin for an explicit choice, or the reason it cannot load.
    private func loadableCandidateID(_ candidate: MediaCandidate) throws -> String {
        guard hasUniqueID(candidate) else {
            throw AppFailure(.unsupportedOperation, "This source cannot be identified uniquely. Choose Automatic.")
        }
        if let reason = candidate.unavailableReason(for: conversionPolicy) {
            throw AppFailure(.unsupportedOperation, reason)
        }
        return candidate.id
    }

    private func hasUniqueID(_ candidate: MediaCandidate) -> Bool {
        sourceCandidates.filter { $0.id == candidate.id }.count == 1
    }

    private static func candidate(presenting source: ResolvedSource, in candidates: [MediaCandidate]) -> MediaCandidate? {
        candidates.first { $0.presents(source) }
    }

    private func requireDiscoveredSource() throws -> URL {
        guard let url = originalSourceURL, selectedSource != nil else {
            throw AppFailure(.unsupportedOperation, "Wait for source discovery to finish.")
        }
        return url
    }

    private func requireOnDemand() throws {
        guard !snapshot.isLive, selectedSource?.isLive != true else {
            throw AppFailure(.unsupportedOperation, "Enhancement is available for on-demand video, not live streams.")
        }
    }

    /// Native HLS audio changes on the installed item. A paired-file audio
    /// choice uses the existing source reload so its tracks remain in sync.
    func selectAudio(_ optionID: String) throws {
        guard !loadInProgress, let selectedSource else {
            throw AppFailure(.unsupportedOperation, "Wait for the video to finish loading.")
        }
        guard let choice = audioChoices.first(where: { $0.snapshot.id == optionID }) else {
            throw AppFailure(.invalidRequest, "This audio choice has expired. Open Audio again.")
        }
        switch choice.kind {
        case .installed(let index):
            guard let item = mediaItem, let group = nativeAudioGroup, group.options.indices.contains(index),
                  NativeMediaOptions.selectable(in: group, for: item).contains(group.options[index]) else {
                throw AppFailure(.unsupportedOperation, "This audio track is unavailable in the current video.")
            }
            player.appliesMediaSelectionCriteriaAutomatically = false
            item.select(group.options[index], in: group)
            selectedNativeAudioID = nil
            refresh()
        case .native(let index):
            guard let item = mediaItem, let group = nativeAudioGroup,
                  selectedSource.hlsAudioOptions.indices.contains(index),
                  let option = Self.matchAudio(selectedSource.hlsAudioOptions[index], in: group) else {
                throw AppFailure(.unsupportedOperation, "This audio track is unavailable in the direct stream.")
            }
            player.appliesMediaSelectionCriteriaAutomatically = false
            item.select(option, in: group)
            selectedNativeAudioID = selectedSource.hlsAudioOptions[index].id
            refresh()
        case .candidate(let index):
            try selectSource(sourceOptionID(index))
        }
    }

    var canAddExternalSubtitles: Bool {
        guard originalSourceURL != nil, !loadInProgress, !snapshot.isLive,
              let source = selectedSource, !source.isLive, source.delivery != .hls else { return false }
        if externalSubtitles != nil { return true }
        guard let duration = snapshot.duration, duration.isFinite, duration > 0 else { return false }
        return true
    }

    var subtitleImportSessionID: UUID { generation }

    func setExternalSubtitles(_ file: URL?, forSession session: UUID? = nil) async throws {
        guard session == nil || session == generation else {
            throw AppFailure(.invalidRequest, "The video changed while choosing subtitles. Add them to the current video again.")
        }
        guard canAddExternalSubtitles, let url = originalSourceURL else {
            throw AppFailure(.unsupportedOperation, "External subtitles require a loaded finite video file. Live and HLS streams are unsupported.")
        }
        let currentGeneration = generation
        let subtitles: ExternalSubtitles?
        if let file {
            subtitles = try await Task.detached(priority: .userInitiated) { try ExternalSubtitles(file: file) }.value
        } else { subtitles = nil }
        try Task.checkCancellation()
        guard generation == currentGeneration else {
            throw AppFailure(.invalidRequest, "The video changed while loading subtitles. Add them to the current video again.")
        }
        externalSubtitles = subtitles
        subtitlePreference = subtitles.map { .track(language: nil, name: $0.name) }
        startLoad(url, preservingQueue: queue != nil, titleOverride: title, sourceChoice: sourceChoice,
                  changingSource: true, enhancement: videoEnhancement,
                  enhancementOutput4K: enhancementOutput4K)
    }

    /// Select an AVFoundation legible option on the installed item. The
    /// receiver keeps its native subtitle rendering and can change this group
    /// independently; no video conversion or local overlay is involved.
    func selectSubtitle(_ optionID: String) throws {
        guard !loadInProgress, let item = mediaItem, let group = nativeSubtitleGroup else {
            throw AppFailure(.unsupportedOperation, "Wait for the video and subtitle tracks to finish loading.")
        }
        let prefix = "\(sourceOptionsGeneration.uuidString)-subtitle-"
        if optionID == prefix + "off" {
            guard group.allowsEmptySelection else {
                throw AppFailure(.unsupportedOperation, "This subtitle track cannot be turned off.")
            }
            item.select(nil, in: group)
            subtitlePreference = .off
        } else {
            guard optionID.hasPrefix(prefix), let index = Int(optionID.dropFirst(prefix.count)),
                  group.options.indices.contains(index) else {
                throw AppFailure(.invalidRequest, "This subtitle choice has expired. Open Subtitles again.")
            }
            let option = group.options[index]
            guard NativeMediaOptions.selectable(in: group, for: item).contains(option) else {
                throw AppFailure(.unsupportedOperation, "This subtitle option is unavailable with the current audio. Choose another option.")
            }
            item.select(option, in: group)
            subtitlePreference = .track(language: option.locale?.identifier, name: nativeSubtitleTitles[index] ?? option.displayName)
        }
        refresh()
    }

    /// The popover's resolution control. On Original it only selects the
    /// resolution for the next enhancement. On an active preset it prepares the
    /// matching output and reloads at the current position through the existing item path.
    func setEnhancementOutput4K(_ enabled: Bool) throws {
        _ = try requireDiscoveredSource()
        try requireOnDemand()
        guard enabled != enhancementOutput4K else { return }
        guard enabled || !requires4KOutput else {
            throw AppFailure(.unsupportedOperation, "This source is above 1080p. Choose 4K to avoid downscaling.")
        }
        switch videoEnhancement {
        case .original:
            enhancementOutput4K = enabled
        case .upscale1080, .upscale4K:
            try selectEnhancement(enabled ? .upscale4K : .upscale1080)
        case .cleanup1080, .cleanup4K:
            try selectEnhancement(enabled ? .cleanup4K : .cleanup1080)
        }
    }

    /// Apply the popover's staged video and enhancement choices in one load.
    /// A nil source ID keeps the current presentation, including its language.
    /// Enhancement cases encode their output resolution; output4K only chooses
    /// the next enhancement's resolution when requesting Original.
    func applyVideoOptions(sourceID: String?, enhancement: VideoEnhancement, output4K: Bool,
                           upscaler: VideoUpscaler? = nil, audioProcessing: AudioProcessingOptions? = nil,
                           recognizeImageSubtitles: Bool? = nil) throws {
        try requireEnhancementAllowed(enhancement)
        let url = try requireDiscoveredSource()
        let target4K = enhancement.targetHeight.map { $0 == 2160 }
            ?? (output4K || requires4KOutput(for: sourceID))
        let processing = audioProcessing ?? self.audioProcessing
        let recognizeImages = recognizeImageSubtitles ?? self.recognizeImageSubtitles
        if processing.isActive || recognizeImages {
            let target: ResolvedSource?
            if sourceID == "automatic" {
                target = try MediaSelector.select(sourceCandidates, policy: conversionPolicy, preferQuality: preferQuality)
            } else if let sourceID {
                guard let index = candidateIndex(forOptionID: sourceID) else {
                    throw AppFailure(.invalidRequest, "This source choice has expired. Open Video options again.")
                }
                target = sourceCandidates[index].source
            } else { target = selectedSource }
            let fileBased = target?.isLive != true && target?.delivery != .hls && (sourceID != nil || !snapshot.isLive)
            if recognizeImages, !fileBased {
                throw AppFailure(.unsupportedOperation, "Image subtitle OCR requires finite file-based video.")
            }
            if processing.isActive, !fileBased || enhancement != .original {
                throw AppFailure(.unsupportedOperation, "Audio adjustments require file-based, on-demand video at Original quality.")
            }
        }
        if sourceID == nil {
            if enhancementJob != nil || enhancement != videoEnhancement || (upscaler != nil && upscaler != videoUpscaler)
                || processing != self.audioProcessing || recognizeImages != self.recognizeImageSubtitles {
                try selectEnhancement(enhancement, upscaler: upscaler, output4K: target4K,
                                      audioProcessing: processing, recognizeImageSubtitles: recognizeImages)
            }
            enhancementOutput4K = target4K
            refresh()
            return
        }
        let candidateID: String?
        if sourceID == "automatic" { candidateID = nil }
        else {
            guard let index = candidateIndex(forOptionID: sourceID) else {
                throw AppFailure(.invalidRequest, "This source choice has expired. Open Video options again.")
            }
            let picked = sourceCandidates[index]
            let language = preferredAudioLanguage
            let matching = picked.source.audio == nil || language == nil ? nil : sourceCandidates.first { candidate in
                candidate.sharesVideo(with: picked) && candidate.audioLanguage == language
                    && candidate.unavailableReason(for: conversionPolicy) == nil
            }
            let candidate = matching ?? picked
            candidateID = try loadableCandidateID(candidate)
            guard enhancement.targetHeight != 1080 || (candidate.height ?? 0) <= 1080 else {
                throw AppFailure(.unsupportedOperation, "This source is above 1080p. Choose 4K to avoid downscaling.")
            }
        }
        guard enhancement == .original || !snapshot.isLive else {
            throw AppFailure(.unsupportedOperation, "Enhancement is available for on-demand video, not live streams.")
        }
        let follows = upscaler == nil && enhancement != .original
        startLoad(url, preservingQueue: queue != nil, titleOverride: title, sourceChoice: candidateID,
                  changingSource: true, enhancement: enhancement,
                  upscaler: upscaler ?? (follows ? SuperResolutionSupport.firstAvailable() : videoUpscaler),
                  followsUpscalerRanking: follows,
                  enhancementOutput4K: target4K, audioProcessing: processing, recognizeImageSubtitles: recognizeImages)
    }

    /// A per-item enhancement: prepare this item's video on the Mac (upscale or
    /// clean up) and reload at the current position, keeping play/pause, receiver and queue. The current
    /// source choice is preserved when it still resolves; a stale identity fails
    /// closed. A new choice may replace an in-flight load after source discovery.
    /// `.original` restores the untouched source.
    private func requireEnhancementAllowed(_ enhancement: VideoEnhancement) throws {
        guard enhancement == .original || allowVideoConversion else {
            throw AppFailure(.unsupportedOperation, "Turn off Avoid video re-encoding in Settings to use Upscale or Clean up & upscale.")
        }
    }

    func selectEnhancement(_ enhancement: VideoEnhancement, upscaler: VideoUpscaler? = nil,
                           output4K: Bool? = nil, audioProcessing: AudioProcessingOptions? = nil,
                           recognizeImageSubtitles: Bool? = nil) throws {
        try requireEnhancementAllowed(enhancement)
        let url = try requireDiscoveredSource()
        try requireOnDemand()
        let follows = upscaler == nil && enhancement != .original
        let backend = upscaler ?? (follows ? SuperResolutionSupport.firstAvailable() : videoUpscaler)
        let optionsChanged = (audioProcessing ?? self.audioProcessing) != self.audioProcessing
            || (recognizeImageSubtitles ?? self.recognizeImageSubtitles) != self.recognizeImageSubtitles
        cancelEnhancement()
        guard enhancement != videoEnhancement || (!follows && backend != videoUpscaler) || optionsChanged else { return }
        if enhancement == .original && videoEnhancement == .original && !optionsChanged {
            videoUpscaler = backend
            followsUpscalerRanking = false
            upscalerNote = nil
            refresh(); return
        }
        if enhancement != .original, !follows, let reason = SuperResolutionSupport.unavailableReason(backend) {
            throw AppFailure(.unsupportedOperation, reason)
        }
        guard enhancement.targetHeight != 1080 || !requires4KOutput else {
            throw AppFailure(.unsupportedOperation, "This source is above 1080p. Choose 4K to avoid downscaling.")
        }
        let pinnedSourceID = sourceChoice == nil
            ? loadPreferences?.pinnedSourceID ?? selectedSource.flatMap { Self.candidate(presenting: $0, in: sourceCandidates) }?.id : nil
        // A direct input is already the presentation being enhanced. Reuse its
        // unmodified plan rather than rediscovering it and pinning an identity
        // whose probe/extractor metadata may change. Website pages still resolve
        // again so expiring extracted URLs and explicit choices are revalidated.
        let directSource = selectedSource.flatMap { selected -> ResolvedSource? in
            guard selected.url == url, selected.audio == nil else { return nil }
            return Self.candidate(presenting: selected, in: sourceCandidates)?.source
        }
        startLoad(url, fallback: directSource, preservingQueue: queue != nil, titleOverride: title, sourceChoice: sourceChoice,
                  changingSource: true, enhancement: enhancement,
                  upscaler: backend,
                  followsUpscalerRanking: follows,
                  enhancementOutput4K: enhancement.targetHeight.map { $0 == 2160 } ?? output4K ?? enhancementOutput4K,
                  pinnedSourceID: pinnedSourceID, audioProcessing: audioProcessing, recognizeImageSubtitles: recognizeImageSubtitles)
    }

    private func sourceOptionID(_ index: Int) -> String { "\(sourceOptionsGeneration.uuidString)-\(index)" }

    private enum AudioChoiceKind { case native(Int), installed(Int), candidate(Int) }
    private struct AudioChoice {
        let snapshot: AudioOptionSnapshot
        let kind: AudioChoiceKind
    }

    private var audioChoices: [AudioChoice] {
        guard let selectedSource else { return [] }
        if selectedSource.delivery == .hls && selectedSource.playbackPath == .direct && !selectedSource.hlsAudioOptions.isEmpty {
            return selectedSource.hlsAudioOptions.enumerated().map { index, option in
                AudioChoice(snapshot: AudioOptionSnapshot(
                    id: "\(sourceOptionsGeneration.uuidString)-audio-native-\(index)",
                    label: option.name), kind: .native(index))
            }
        }
        guard let current = Self.candidate(presenting: selectedSource, in: sourceCandidates),
              current.source.audio != nil else {
            guard let group = nativeAudioGroup, let item = mediaItem else { return [] }
            let selectable = NativeMediaOptions.selectable(in: group, for: item)
            return group.options.enumerated().compactMap { index, option -> AudioChoice? in
                guard selectable.contains(option) else { return nil }
                let name = (nativeAudioTitles[index] ?? option.displayName).trimmingCharacters(in: .whitespacesAndNewlines)
                var label = name.isEmpty || name.count > 80 || name.contains("://") ? "Audio \(index + 1)" : name
                if preparedMedia != nil {
                    let types = option.mediaSubTypes.map { $0.uint32Value }
                    let codec = types.contains(kAudioFormatMPEG4AAC) ? "AAC"
                        : types.contains(kAudioFormatEnhancedAC3) ? "Dolby Digital Plus"
                        : types.contains(kAudioFormatAC3) ? "Dolby Digital" : nil
                    if let codec, !label.localizedCaseInsensitiveContains(codec) { label += " (\(codec))" }
                }
                return AudioChoice(snapshot: AudioOptionSnapshot(
                    id: "\(sourceOptionsGeneration.uuidString)-audio-installed-\(index)", label: label), kind: .installed(index))
            }
        }
        return sourceCandidates.enumerated().compactMap { index, candidate in
            guard candidate.sharesVideo(with: current), let label = candidate.audioDescription else { return nil }
            return AudioChoice(snapshot: AudioOptionSnapshot(
                id: "\(sourceOptionsGeneration.uuidString)-audio-candidate-\(index)",
                label: label,
                unavailableReason: candidate.unavailableReason(for: conversionPolicy)),
                kind: .candidate(index))
        }
    }

    private static func matchAudio(_ choice: HLSAudioOption, in group: AVMediaSelectionGroup) -> AVMediaSelectionOption? {
        let matches = group.options.filter { option in
            guard let language = choice.language, let locale = option.locale else { return false }
            let wanted = language.lowercased().replacingOccurrences(of: "_", with: "-")
            let available = locale.identifier.lowercased().replacingOccurrences(of: "_", with: "-")
            return available == wanted || available.split(separator: "-").first == wanted.split(separator: "-").first
        }
        if matches.count == 1 { return matches[0] }
        return (matches.isEmpty ? group.options : matches).first {
            $0.displayName.localizedCaseInsensitiveCompare(choice.name) == .orderedSame
        }
    }

    /// Short quality label for a candidate, e.g. "720p60". Frame rate only
    /// appears above 30 so ordinary presentations stay "720p".
    private static func qualityLabel(_ candidate: MediaCandidate) -> String? {
        guard let height = candidate.height else { return nil }
        return qualityLabel(height: Int(min(height, 100_000)), frameRate: candidate.frameRate)
    }

    private static func qualityLabel(height: Int?, frameRate: Double?) -> String? {
        guard let height, height > 0 else { return nil }
        var label = "\(height)p"
        if let frameRate, frameRate.isFinite, frameRate > 30 { label += "\(Int(frameRate))" }
        return label
    }

    /// Match the selected source back to its candidate to recover its quality.
    private static func qualityLabel(for source: ResolvedSource, in candidates: [MediaCandidate]) -> String? {
        if let variant = source.hlsVariant { return qualityLabel(height: variant.height, frameRate: variant.frameRate) }
        return candidate(presenting: source, in: candidates).flatMap(qualityLabel)
    }

    private static func candidatesHeight(for source: ResolvedSource, in candidates: [MediaCandidate]) -> Double? {
        if let variant = source.hlsVariant { return Double(variant.height) }
        return candidate(presenting: source, in: candidates)?.height
    }

    private var sourceOptions: [SourceOptionSnapshot]? {
        guard !sourceCandidates.isEmpty else { cachedSourceOptions = nil; cachedSourceOptionsToken = ""; return nil }
        let token = "\(sourceOptionsGeneration.uuidString)|\(conversionPolicy)|\(sourceCandidates.count)|"
            + sourceCandidates.map(\.id).joined(separator: ",")
        if token == cachedSourceOptionsToken { return cachedSourceOptions }
        let built = sourceCandidates.enumerated().map { index, candidate in
            let videoIndex = sourceCandidates.firstIndex { $0.sharesVideo(with: candidate) } ?? index
            let quality: String
            if let base = Self.qualityLabel(candidate) {
                quality = base + (candidate.source.delivery == .hls && candidate.source.hlsVariant == nil ? " maximum (adaptive)" : "")
            } else { quality = "Quality unknown" }
            return SourceOptionSnapshot(id: sourceOptionID(index), quality: quality,
                audio: candidate.audioDescription, playbackPath: candidate.source.playbackPath,
                unavailableReason: !hasUniqueID(candidate)
                    ? "This source cannot be identified uniquely. Choose Automatic."
                    : candidate.unavailableReason(for: conversionPolicy),
                videoGroupID: "\(sourceOptionsGeneration.uuidString)-video-\(videoIndex)",
                bitrate: candidate.bitrate, isAdaptive: candidate.source.delivery == .hls && candidate.source.hlsVariant == nil)
        }
        cachedSourceOptionsToken = token
        cachedSourceOptions = built
        return built
    }

    private func startPlaylistLoad(_ url: URL, autoplay: Bool = false, waitForReceiver: Bool = false) {
        let retryRoute = hasOpenedPicker || playbackOutputAvailable
        resetItem(keepPlayerItem: true)
        probeWhenReady = retryRoute
        let id = generation
        loading = true
        resolving = true
        playWhenReady = autoplay
        waitsForAutoplayReceiver = waitForReceiver
        playbackRequested = autoplay
        title = "YouTube playlist"
        notice = nil
        refresh()
        let resolver = resolvePlaylist
        loadTask = Task { [weak self] in
            defer { self?.drainingLoads.removeValue(forKey: id) }
            do {
                let playlist = try await resolver(url)
                guard let self, !Task.isCancelled, self.generation == id else { return }
                self.loadTask = nil
                self.queue = QueueState(title: playlist.title, entries: playlist.entries,
                                        truncated: playlist.truncated, currentIndex: 0)
                if playlist.entries.contains(where: { $0.url != nil }) {
                    self.recordHistory(url, title: playlist.title, kind: .playlist)
                }
                self.inspectorPage = .playlist
                self.notice = self.notice ?? (playlist.truncated
                    ? "This playlist was limited to the first \(SourceResolver.maximumPlaylistEntries) items."
                    : nil)
                self.loadQueueItem(at: 0, direction: 1, autoplay: self.playWhenReady)
            } catch {
                guard let self, !Task.isCancelled, self.generation == id else { return }
                self.fail((error as? ResolutionFailure)?.reason ?? .resolutionFailed)
            }
        }
        drainingLoads[id] = loadTask
    }

    private func cancelEnhancement() {
        guard let id = enhancementJob?.id else { return }
        enhancementJob = nil
        drainingLoads[id]?.cancel()
    }

    private static func applying(_ preferences: LoadPreferences, to original: ResolvedSource,
                                 height: Double?) throws -> ResolvedSource {
        var source = original
        var choice = preferences.enhancement
        if (height ?? 0) > 1080 {
            if choice == .upscale1080 { choice = .upscale4K }
            if choice == .cleanup1080 { choice = .cleanup4K }
        }
        if choice != .original {
            let cleanupOnly = choice.cleansUp && height == choice.targetHeight.map(Double.init)
            source = source.withEnhancement(choice, upscaler: cleanupOnly ? .automatic : preferences.upscaler,
                followsUpscalerRanking: preferences.followsUpscalerRanking && !cleanupOnly)
        }
        source = source.withAudioProcessing(preferences.audioProcessing)
            .withImageSubtitleRecognition(preferences.recognizeImageSubtitles)
        if let subtitles = preferences.externalSubtitles {
            guard !source.isLive else { throw AppFailure(.unsupportedOperation, "External subtitles are unavailable for live streams.") }
            source = source.withExternalSubtitles(subtitles)
        }
        source.preparationPosition = preferences.resumePosition
        return source
    }

    // Keep serving the original until the new delivery has passed native inspection.
    private func stageEnhancement(_ url: URL, fallback: ResolvedSource?, preferences: LoadPreferences,
                                  prepare: @escaping @Sendable (ResolvedSource) async throws -> PreparedMedia) {
        cancelEnhancement()
        let id = UUID()
        enhancementJob = (id, preferences)
        upscalerNote = nil
        refresh()
        drainingLoads[id] = Task { [weak self] in
            guard let self else { return }
            var pending: PreparedMedia?
            var relay: HTTPMediaRelay?
            defer {
                if let pending { drain(pending) }
                relay?.stop()
                drainingLoads[id] = nil
                if enhancementJob?.id == id { enhancementJob = nil; refresh() }
            }
            do {
                let candidates: [MediaCandidate]
                var base: ResolvedSource
                if let fallback {
                    candidates = sourceCandidates
                    base = fallback.withConversionPolicy(preferences.conversion)
                } else {
                    candidates = try await resolveCandidates(url)
                    base = try MediaSelector.select(candidates, policy: preferences.conversion,
                        sourceID: sourceChoice ?? preferences.pinnedSourceID, preferQuality: preferences.preferQuality)
                    if sourceChoice == nil { base = MediaSelector.enhancementInput(for: base, in: candidates) }
                }
                try Task.checkCancellation()
                guard !base.isLive else { throw PreparationFailure.unsupported }
                let source = try Self.applying(preferences, to: base, height: Self.candidatesHeight(for: base, in: candidates))
                if let variant = source.hlsVariant {
                    relay = try await HTTPMediaRelay.start(source: source.url, variant: variant)
                }
                let input = relay?.url.map { source.withPreparationInput($0) } ?? source
                let trace = PreparationDiagnosticRecorder()
                let media = try await PreparationTrace.$current.withValue(trace) { try await prepare(input) }
                pending = media
                try Task.checkCancellation()
                let asset = AVURLAsset(url: media.url)
                guard try await asset.load(.isPlayable) else { throw PreparationFailure.failed }
                if media.usesBoundedCache, let position = finite(player.currentTime().seconds) {
                    try await media.prepareSeek(at: position)
                }
                if let failure = media.productionFailure { throw failure }
                guard enhancementJob?.id == id, !Task.isCancelled, !ended, failure == nil,
                      playbackRequested, playbackOutputAvailable else { return }
                let staged = StagedEnhancement(media: media, asset: asset, relay: relay, trace: trace)
                pending = nil; relay = nil; enhancementJob = nil
                sourceCandidates = candidates
                startLoad(url, fallback: base, preservingQueue: queue != nil, titleOverride: title,
                          sourceChoice: sourceChoice, changingSource: true, preferences: preferences, staged: staged)
            } catch {
                guard enhancementJob?.id == id, !Task.isCancelled else { return }
                upscalerNote = "Could not prepare the enhancement. The current video is unchanged."
                notice = upscalerNote
            }
        }
    }

    private func startLoad(_ url: URL, retry: Bool = false, fallback: ResolvedSource? = nil,
                           preservingQueue: Bool = false, autoplay: Bool = false, waitForReceiver: Bool = false,
                           titleOverride: String? = nil, sourceChoice: String? = nil,
                           changingSource: Bool = false, enhancement: VideoEnhancement? = nil,
                           upscaler: VideoUpscaler? = nil,
                           followsUpscalerRanking: Bool? = nil,
                           enhancementOutput4K: Bool? = nil,
                           pinnedSourceID: String? = nil,
                           audioProcessing: AudioProcessingOptions? = nil,
                           recognizeImageSubtitles: Bool? = nil,
                           preferences: LoadPreferences? = nil, recordHistory: Bool = false,
                           liveChannel: Bool? = nil, staged: StagedEnhancement? = nil, allowShareDownload: Bool = false) {
        let resumedPosition = changingSource && !snapshot.isLive
            ? (pendingResumePosition ?? pendingSeek
                ?? ((!loadInProgress && !probing && !probeRestoring)
                    ? finite(player.currentTime().seconds) : snapshot.position)) : nil
        let shouldResumePlaying = changingSource && (playWhenReady || playbackRequested)
        let previouslyPlayed = changingSource && hasPlayed
        let autoplay = autoplay || shouldResumePlaying
        var preferences = preferences ?? LoadPreferences(conversion: conversionPolicy, preferQuality: preferQuality,
                                                         enhancement: enhancement ?? .original,
                                                         upscaler: upscaler ?? (changingSource || retry || fallback != nil
                                                            ? videoUpscaler : VideoUpscaler.preferred()),
                                                         followsUpscalerRanking: followsUpscalerRanking
                                                            ?? ((changingSource || retry || fallback != nil) && self.followsUpscalerRanking),
                                                         enhancementOutput4K: enhancementOutput4K ?? false,
                                                         pinnedSourceID: pinnedSourceID,
                                                         subtitle: changingSource || retry || fallback != nil
                                                            ? subtitlePreference : nil)
        if let audioProcessing { preferences.audioProcessing = audioProcessing }
        else if staged == nil, changingSource || retry || fallback != nil { preferences.audioProcessing = self.audioProcessing }
        if let recognizeImageSubtitles { preferences.recognizeImageSubtitles = recognizeImageSubtitles }
        else if staged == nil, changingSource || retry || fallback != nil { preferences.recognizeImageSubtitles = self.recognizeImageSubtitles }
        if staged == nil, changingSource || retry || fallback != nil { preferences.externalSubtitles = externalSubtitles }
        if preferences.enhancement == .original { preferences.followsUpscalerRanking = false }
        if changingSource {
            preferences.resumePosition = resumedPosition
            preferences.resumeDuration = snapshot.duration ?? loadPreferences?.resumeDuration
        }
        if changingSource || retry || fallback != nil { preferences.followsLive = liveFollowRequested }
        if staged == nil, changingSource, sourceChoice == self.sourceChoice,
           preferences.enhancement != .original, !loadInProgress, failure == nil,
           player.timeControlStatus == .playing, playbackRequested, pendingSeek == nil, !snapshot.isLive,
           preparedMedia == nil, authenticatedMedia == nil, sharePlayback == nil,
           selectedSource?.playbackPath == .direct, let prepareSource {
            stageEnhancement(url, fallback: fallback, preferences: preferences, prepare: prepareSource)
            return
        }
        if !retry && !changingSource && fallback == nil { recoveredPlayer = false }
        let retryRoute = hasOpenedPicker || playbackOutputAvailable
        let retainedCandidates = fallback == nil ? [] : sourceCandidates
        let receiverReplacement = player.currentItem != nil && (playbackOutputAvailable || playWhenReady)
        let canInspectBeforePlayback = player.currentItem == nil || waitingScreen.ownsCurrentItem
        let retainReceiver = keepReceiverOnFailure || playbackOutputAvailable || waitingScreen.isActive
        let retainedInspection = changingSource || retry || fallback != nil ? inspectedSourceHeight : nil
        let retainedVideoSample = fallback != nil ? sampledVideo : nil
        let retainedSampleStatus = fallback != nil ? sampleInspectionStatus : nil
        let retainedLiveChannel = liveChannel ?? ((changingSource || retry || fallback != nil) && loadingLiveChannel)
        let retainedAutoplayDeadline = autoplay && (preservingQueue || retry || fallback != nil)
            ? autoplayRouteDeadline : nil
        let retainedReceiverWait = autoplay && (waitForReceiver
            || ((preservingQueue || retry || fallback != nil || changingSource) && waitsForAutoplayReceiver))
        let retainedChannel = changingSource || retry || fallback != nil ? selectedIPTVChannelID : nil
        let retainedHistoryURL = changingSource || retry || fallback != nil ? pendingHistoryURL : nil
        let retainedHistoryID = changingSource || retry || fallback != nil ? playbackHistoryID : nil
        let retainedAuthentication = originalSourceURL == url && (changingSource || retry || fallback != nil)
            ? authenticatedMedia : nil
        if retainedAuthentication != nil { authenticatedMedia = nil }
        let retainedShare = originalSourceURL == url && (changingSource || retry || fallback != nil) ? sharePlayback : nil
        if retainedShare != nil { sharePlayback = nil }
        let warmed = preservingQueue && recordHistory && upcoming?.url == url
            && upcoming?.index == queue?.currentIndex && (upcoming?.expires ?? .now) > .now ? upcoming : nil
        resetItem(keepPlayerItem: true, preserveQueue: preservingQueue)
        if let staged {
            preparedMedia = staged.media
            variantMediaRelay = staged.relay
        }
        liveFollowRequested = preferences.followsLive
        replacingReceiverItem = receiverReplacement
        keepReceiverOnFailure = retainReceiver
        loadingLiveChannel = retainedLiveChannel
        pendingHistoryURL = recordHistory ? url : retainedHistoryURL
        playbackHistoryID = retainedHistoryID
        authenticatedMedia = retainedAuthentication
        sharePlayback = retainedShare
        selectedIPTVChannelID = retainedChannel
        hasPlayed = previouslyPlayed
        inspectedSourceHeight = retainedInspection
        sampledVideo = retainedVideoSample
        sampleInspectionStatus = retainedSampleStatus
        autoplayRouteDeadline = retainedAutoplayDeadline
        waitsForAutoplayReceiver = retainedReceiverWait
        loadPreferences = preferences
        pendingResumePosition = preferences.resumePosition
        subtitlePreference = preferences.subtitle
        self.audioProcessing = preferences.audioProcessing
        self.recognizeImageSubtitles = preferences.recognizeImageSubtitles
        externalSubtitles = preferences.externalSubtitles
        videoEnhancement = preferences.enhancement
        videoUpscaler = preferences.upscaler
        self.followsUpscalerRanking = preferences.followsUpscalerRanking
        self.enhancementOutput4K = preferences.enhancementOutput4K
        originalSourceURL = url
        self.sourceChoice = sourceChoice
        self.changingSource = changingSource
        sourceCandidates = retainedCandidates
        probeWhenReady = retryRoute
        let id = generation
        loading = true
        resolving = fallback == nil && SourceResolver.needsResolution(url)
        websiteURL = SourceResolver.needsResolution(url) ? url : nil
        retriedResolution = retry
        title = titleOverride ?? (url.isFileURL ? url.lastPathComponent : (url.host ?? "Video"))
        playWhenReady = autoplay
        pendingAutoplaySeek = autoplay && preferences.resumePosition == nil
        playbackRequested = autoplay
        if !preservingQueue { notice = nil }
        upscalerNote = nil
        refresh()
        let resolver = resolveCandidates
        let policy = preferences.conversion
        loadTask = Task { [weak self] in
            defer { self?.drainingLoads.removeValue(forKey: id) }
            do {
                let discovery = HLSVideoEvidence.Discovery()
                var source: ResolvedSource
                if let fallback {
                    source = fallback.withConversionPolicy(fallback.playbackPath == .remux ? fallback.conversionPolicy : policy)
                }
                else {
                    guard let self else { return }
                    let resolvedURL: URL
                    if url.scheme == "airthrow-share", let existing = self.sharePlayback {
                        resolvedURL = existing.url
                    } else if url.scheme == "airthrow-share" {
                        let resource = try await self.networkLibrary.resolve(url, allowDownload: allowShareDownload)
                        guard !Task.isCancelled, self.generation == id else { resource.stop(); return }
                        self.sharePlayback = resource
                        resolvedURL = resource.url
                    } else { resolvedURL = try await self.authenticatedURL(for: url, generation: id) }
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    let candidates = try await HLSVideoEvidence.$discovery.withValue(discovery) {
                        if let warmed, resolvedURL == url { return warmed.candidates }
                        return try await resolver(resolvedURL)
                    }
                    guard !Task.isCancelled, self.generation == id else { return }
                    self.sourceCandidates = candidates
                    self.resolving = false
                    self.refresh()
                    if let sourceChoice {
                        // The choice was validated against the presented options.
                        // Re-resolution can change that set, so revalidate the
                        // identity against the freshly resolved candidates before
                        // asking the selector to resolve it: a vanished candidate
                        // keeps its existing recovery message, while a newly
                        // duplicated identity must be refused as ambiguous.
                        let matches = candidates.filter { $0.id == sourceChoice }
                        guard !matches.isEmpty else {
                            throw AppFailure(.unsupportedOperation, "This source is no longer available. Choose Automatic or another source.")
                        }
                        guard matches.count == 1 else {
                            throw AppFailure(.unsupportedOperation, "This source cannot be identified uniquely. Choose Automatic.")
                        }
                    }
                    source = try MediaSelector.select(candidates, policy: policy,
                                                      sourceID: sourceChoice ?? preferences.pinnedSourceID,
                                                      preferQuality: preferences.preferQuality)
                }
                if sourceChoice == nil, preferences.enhancement != .original, fallback == nil, let self {
                    source = MediaSelector.enhancementInput(for: source, in: self.sourceCandidates)
                }
                guard let self, !Task.isCancelled, self.generation == id else { return }
                if self.loadingLiveChannel { source = source.withLivePresentation() }
                let sourceHeight = Self.candidatesHeight(for: source, in: self.sourceCandidates)
                source = try Self.applying(preferences, to: source, height: sourceHeight)
                self.videoEnhancement = source.enhancement
                if source.enhancement != .original { self.videoUpscaler = source.upscaler }
                if (sourceHeight ?? 0) > 1080 { self.enhancementOutput4K = true }
                if staged == nil, let variant = source.hlsVariant {
                    let relay = try await HTTPMediaRelay.start(source: source.url, variant: variant)
                    guard !Task.isCancelled, self.generation == id else { relay.stop(); return }
                    self.variantMediaRelay = relay
                }
                // Inspect before mounting an unknown streaming item, not while it is
                // playing. Unknown metadata stays native; only a positively
                // identified HEVC-in-TS HLS presentation changes its plan.
                // Helpers receive a local sample, never the protected origin.
                let checkCompatibility = self.enableCompatibilityFallback && self.prepareSource != nil
                    && MediaSelector.shouldInspectCompatibility(of: source)
                if (checkCompatibility || (self.inspectFirstLiveInput && canInspectBeforePlayback && source.isLive)),
                   fallback == nil, source.playbackPath == .direct,
                   !source.needsPreparationPipeline, !source.url.isFileURL {
                    self.inspectFirstLiveInput = false
                    self.sampleInspectionStatus = .pending
                    self.refresh()
                    let sample = await HLSVideoEvidence.$discovery.withValue(discovery) {
                        await self.inspectStreamingVideo(self.variantMediaRelay?.url ?? source.url)
                    }
                    guard !Task.isCancelled, self.generation == id else { return }
                    self.sampledVideo = sample
                    self.sampleInspectionStatus = sample == nil ? .unavailable : .complete
                    if sample?.isLive == true { source = source.withLivePresentation() }
                    if checkCompatibility, let remux = MediaSelector.remuxFallback(for: source, sampledVideo: sample) {
                        source = remux
                        self.notice = "Preparing a compatible stream for AirPlay."
                    }
                }
                self.selectedSource = source
                // Works for the remux fallback too: it reuses the original
                // candidates, so the fallback keeps the source's quality label.
                self.selectedQuality = Self.qualityLabel(for: source, in: self.sourceCandidates)
                if let sourceTitle = source.title, self.selectedIPTVChannelID == nil { self.title = sourceTitle }
                self.resolving = false
                var playbackURL = self.variantMediaRelay?.url ?? source.url
                if source.needsPreparationPipeline {
                    let trace = staged?.trace ?? PreparationDiagnosticRecorder()
                    self.preparationTrace = trace
                    guard let prepareSource = self.prepareSource else { throw PreparationFailure.unsupported }
                    self.preparing = true
                    self.timeoutTask?.cancel()
                    self.refresh()
                    var preparationInput = self.variantMediaRelay?.url.map { source.withPreparationInput($0) } ?? source
                    // Keep protected origins out of helper arguments. The
                    // app owns upstream requests; helpers see an opaque loopback route.
                    if self.variantMediaRelay == nil, source.plannedPath == .remux, source.videoKnownPresent,
                       !source.url.isFileURL, source.headers.isEmpty, source.audio == nil {
                        let relay = try await HTTPMediaRelay.start(source: source.url, host: "127.0.0.1")
                        guard !Task.isCancelled, self.generation == id, let local = relay.url else {
                            relay.stop(); return
                        }
                        self.preparationInputRelay = relay
                        preparationInput = source.withPreparationInput(local)
                    }
                    let prepared = try await PreparationTrace.$current.withValue(trace) {
                        if let staged { return staged.media }
                        return try await prepareSource(preparationInput)
                    }
                    guard !Task.isCancelled, self.generation == id else {
                        prepared.stop(); await prepared.waitForProducer(); return
                    }
                    self.preparedMedia = prepared
                    if let used = prepared.resolvedUpscaler { self.videoUpscaler = used }
                    if let from = prepared.upscalerFellBackFrom, let used = prepared.resolvedUpscaler, from != used {
                        let message = "\(from.label) is unavailable for this video. Using \(used.label)."
                        self.upscalerNote = message
                        self.notice = self.notice.map { $0.isEmpty ? message : $0 + " " + message } ?? message
                    }
                    self.actualPlaybackPath = prepared.playbackPath
                    self.selectedQuality = Self.qualityLabel(height: prepared.videoHeight,
                                                              frameRate: prepared.videoFrameRate)
                        ?? self.selectedQuality
                    if let failure = prepared.productionFailure { throw failure }
                    prepared.onFailure = { [weak self] failure in
                        guard let self, self.generation == id else { return }
                        // The prepared URL already reached this session. A later
                        // producer failure ends it rather than advancing a queue.
                        self.preparationTrace?.failed(failure)
                        self.fail(failure.reason, advancingQueue: false)
                    }
                    prepared.onReadyRangesChanged = { [weak self, weak prepared] in
                        guard let self, self.generation == id, self.preparedMedia === prepared else { return }
                        self.refresh()
                    }
                    playbackURL = prepared.url
                    self.preparing = false
                }
                self.scheduleLoadTimeout(id: id)
                self.refresh()
                let cachedAsset = warmed?.asset?.url == playbackURL ? warmed?.asset : nil
                let asset = staged?.asset ?? cachedAsset ?? AVURLAsset(url: playbackURL)
                self.loadingAsset = asset
                let playable = try await asset.load(.isPlayable)
                if ProcessInfo.processInfo.environment["AIRTHROW_DIAGNOSE_HLS_VARIANTS"] == "1",
                   source.playbackPath == .direct, source.delivery == .hls {
                    // Ask the installed asset for advertised attributes; never
                    // access a variant URL or export manifest/provider text.
                    let variants = try? await asset.load(.variants)
                    guard !Task.isCancelled, self.generation == id else { return }
                    self.hlsVariantCount = variants?.count
                    self.hlsVariants = variants.map(MediaDiagnostics.hlsVariants)
                }
                let video = try await asset.loadTracks(withMediaType: .video)
                // HLS may expose alternate audio as media-selection options.
                // An inspection error is unknown, not proof of a silent source.
                let audio = try? await asset.loadTracks(withMediaType: .audio)
                let audibleGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
                let legibleGroup = try? await asset.loadMediaSelectionGroup(for: .legible)
                // HLS displayName may contain only the language, while its
                // common title retains authored names such as AAC Stereo.
                var audioTitles: [Int: String] = [:]
                if self.preparedMedia != nil, let audibleGroup {
                    for (index, option) in audibleGroup.options.enumerated() {
                        if let title = option.commonMetadata.first(where: { $0.commonKey == .commonKeyTitle }),
                           let name = try? await title.load(.stringValue) {
                            audioTitles[index] = name
                        }
                    }
                }
                let metadataTitle = await self.metadataTitle(from: asset)
                var detectedAudio: Bool?
                if let audio {
                    if !audio.isEmpty {
                        detectedAudio = true
                    } else {
                        // Empty AVAsset tracks/options are inconclusive for HLS.
                        detectedAudio = audibleGroup?.options.isEmpty == false ? true : (video.isEmpty ? nil : false)
                    }
                }
                guard !Task.isCancelled, self.generation == id, self.failure == nil else { return }
                guard playable else {
                    self.fail(.unreadableMedia)
                    return
                }
                var videoConfirmed = source.needsPreparation || source.videoKnownPresent || !video.isEmpty
                if !videoConfirmed, !self.loadingLiveChannel, !source.isLive {
                    // Streaming assets can hide their tracks after an AirPlay
                    // handoff. Inspect the presentation itself without relying
                    // on a file extension, provider, or previously loaded item.
                    videoConfirmed = await self.inspectVideoEvidence(playbackURL)
                }
                guard !Task.isCancelled, self.generation == id, self.failure == nil else { return }
                // A routed HLS item can become ready without exposing local
                // video tracks or a presentation size. Preserve inspected
                // presentation evidence so queue handoff does not wait forever.
                // Preparation returns only after ffprobe has selected a supported
                // video stream. Once routed, AVPlayer may expose no local tracks,
                // so retain that evidence just as we do for inspected native HLS.
                self.hasVideo = videoConfirmed
                self.hasAudio = detectedAudio
                if source.title == nil, let metadataTitle { self.title = metadataTitle }
                let reusable = warmed?.item.flatMap { $0.asset === asset && $0.status != .failed ? $0 : nil }
                let item = reusable ?? self.makePlayerItem(asset)
                self.nativeAudioGroup = audibleGroup?.options.isEmpty == false ? audibleGroup : nil
                self.nativeAudioTitles = audioTitles
                self.selectedNativeAudioID = nil
                self.nativeSubtitleGroup = legibleGroup?.options.isEmpty == false ? legibleGroup : nil
                var subtitleTitles: [Int: String] = [:]
                if let legibleGroup {
                    for (index, option) in legibleGroup.options.enumerated() {
                        if let title = option.commonMetadata.first(where: { $0.commonKey == .commonKeyTitle }),
                           let name = try? await title.load(.stringValue), name.count <= 100 {
                            subtitleTitles[index] = name
                        }
                    }
                }
                guard !Task.isCancelled, self.generation == id else { return }
                self.nativeSubtitleTitles = subtitleTitles
                if source.delivery == .hls, source.playbackPath == .direct,
                   let group = audibleGroup, !source.hlsAudioOptions.isEmpty {
                    // YouTube can mark both the original and a dub DEFAULT=NO.
                    // Prefer the explicitly identified original over the Mac's
                    // system language, then the manifest's default if present.
                    let preferred = source.hlsAudioOptions.first(where: { $0.isOriginal })
                        ?? source.hlsAudioOptions.first(where: { $0.isDefault })
                    if let preferred, let option = Self.matchAudio(preferred, in: group) {
                        self.player.appliesMediaSelectionCriteriaAutomatically = false
                        item.select(option, in: group)
                        self.selectedNativeAudioID = preferred.id
                    } else {
                        self.player.appliesMediaSelectionCriteriaAutomatically = true
                    }
                } else {
                    self.player.appliesMediaSelectionCriteriaAutomatically = true
                }
                if let group = self.nativeSubtitleGroup, let preference = self.subtitlePreference {
                    switch preference {
                    case .off:
                        if group.allowsEmptySelection { item.select(nil, in: group) }
                    case .track(let language, let name):
                        let matching = group.options.enumerated().first { index, option in
                            (language == nil || option.locale?.identifier == language)
                                && (option.displayName == name || subtitleTitles[index] == name)
                        }?.element ?? group.options.first { option in
                            option.locale?.identifier == language && language != nil
                        }
                        if let matching { item.select(matching, in: group) }
                    }
                }
                // Keep local HLS updates flowing while Load stays paused.
                if self.preparedMedia?.url.pathExtension == "m3u8" {
                    item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
                }
                // A growing EVENT playlist can open at its live edge; seek the
                // prepared item back to the start once it is ready.
                self.pendingInitialSeek = self.preparedMedia?.sourceDuration != nil
                self.itemObservations = [
                    self.refreshOnChange(of: item, \.status, generation: id),
                    self.refreshOnChange(of: item, \.tracks, generation: id),
                    self.refreshOnChange(of: item, \.presentationSize, generation: id),
                    self.refreshOnChange(of: item, \.seekableTimeRanges, generation: id)
                ]
                #if compiler(>=6.4)
                let endedNotification = AVPlayerItem.didPlayToEndTimeNotification
                let failedNotification = AVPlayerItem.failedToPlayToEndTimeNotification
                #else
                let endedNotification = Notification.Name.AVPlayerItemDidPlayToEndTime
                let failedNotification = Notification.Name.AVPlayerItemFailedToPlayToEndTime
                #endif
                self.notifications.append(NotificationCenter.default.addObserver(forName: endedNotification, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.generation == id else { return }
                        if self.probing {
                            // A short clip may end while the receiver picker is open.
                            // Keep the muted negotiation alive until its bounded timeout.
                            let negotiationID = self.probeID
                            self.player.seek(to: .zero) { [weak self] finished in
                                Task { @MainActor in
                                    guard finished, let self, self.generation == id,
                                          self.probeID == negotiationID, self.probing else { return }
                                    self.player.play()
                                }
                            }
                            return
                        }
                        // A delayed probe-end notification must not unload or
                        // advance the queue while the handoff is being rewound.
                        if self.probeRestoring || self.probeRestoreFailed || self.pendingSeek != nil {
                            self.player.pause()
                            return
                        }
                        self.ended = true
                        self.checkpointHistory(force: true, completed: true)
                        let repeatCurrent = self.queue?.repeatMode == .one
                        let hasNext = repeatCurrent || self.queue?.hasNext == true
                        if QueuePolicy.shouldAdvanceAfterEnd(hasPlayed: self.hasPlayed,
                            externalPlaybackActive: self.playbackOutputAvailable,
                            isProbing: self.probing, hasNext: hasNext), let queue = self.queue,
                           let next = repeatCurrent ? queue.currentIndex : queue.adjacent(to: queue.currentIndex, direction: 1) {
                            self.loadQueueItem(at: next, direction: 1, autoplay: true)
                        } else if self.queue != nil {
                            self.ended = true
                            self.playbackRequested = false
                            self.player.pause()
                            if !hasNext { self.notice = "End of playlist." }
                            self.refresh()
                        } else if self.afterPlaybackBehavior() == .unloadVideo {
                            self.stop()
                            self.notice = "Playback finished. The video was unloaded."
                        } else {
                            self.ended = true
                            self.playbackRequested = false
                            self.player.pause()
                            self.refresh()
                        }
                    }
                })
                self.notifications.append(NotificationCenter.default.addObserver(forName: failedNotification, object: item, queue: .main) { [weak self] notification in
                    let errorCode = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)?.code
                    let errors = MediaDiagnostics.numericErrors(for: notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError)
                    let reason = MediaDiagnostics.reason(
                        for: notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError,
                        fallback: .playbackInterrupted)
                    Task { @MainActor in
                        guard let self, self.generation == id else { return }
                        self.fail(reason, errorCode: errorCode, errors: errors)
                    }
                })
                self.notifications.append(NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.generation == id else { return }
                        if item.status == .readyToPlay, self.mediaItem === item {
                            self.synchronizeNativeMediaSelection(in: item)
                        }
                        self.refresh()
                        self.updateNowPlaying()
                    }
                })
                self.notifications.append(NotificationCenter.default.addObserver(
                    forName: AVPlayerItem.timeJumpedNotification, object: item, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.generation == id, self.mediaItem === item else { return }
                        self.refresh()
                        self.updateNowPlaying()
                    }
                })
                self.mediaItem = item
                self.nowPlayingLanguages = NowPlayingLanguages(audio: self.nativeAudioGroup,
                    subtitles: self.nativeSubtitleGroup, generation: id)
                if #available(macOS 15, *) {
                    let observer = NativePlaybackMetricsObserver()
                    self.metricsObserver = observer
                    observer.start(item: item) { [weak self, weak item] in
                        guard let self, self.generation == id, self.mediaItem === item else { return }
                        self.refresh()
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.monitorDelivery(playbackURL)
                if !source.isLive {
                    if let prepared = self.preparedMedia, playbackURL.pathExtension.lowercased() == "m3u8" {
                        self.timelinePreviews.configure(prepared: prepared)
                    } else {
                        self.timelinePreviews.configure(url: playbackURL)
                    }
                }
                if self.integratesWithSystemPlayback, !source.isLive {
                    let fileBased = source.delivery != .hls && playbackURL.pathExtension.lowercased() != "m3u8"
                    self.nowPlayingArtwork.load(url: playbackURL, allowVideoFrame: fileBased) { [weak self, weak item] in
                        guard let self, self.generation == id, self.mediaItem === item else { return }
                        self.updateNowPlaying()
                    }
                }
                self.refresh()
            } catch {
                guard let self, !Task.isCancelled, self.generation == id else { return }
                if case let PreparationFailure.videoConversionRequired(height, frameRate) = error {
                    self.selectedQuality = Self.qualityLabel(height: height, frameRate: frameRate)
                    self.fail(.preparationRequired,
                              message: "This source needs video re-encoding. Turn off Avoid video re-encoding in Settings, then reload.")
                    return
                }
                if case PreparationFailure.conversionWouldDownscale = error {
                    self.fail(.preparationRequired,
                              message: "This output would downscale the source. Choose 4K or Original.")
                    return
                }
                if let failure = error as? ShareError {
                    self.fail(.loadFailed, message: failure.localizedDescription, advancingQueue: false)
                    return
                }
                if let failure = error as? HTTPLoginFailure {
                    self.fail(.httpAuthenticationRequired, message: failure.message, advancingQueue: false)
                    return
                }
                // Keep a validator's specific message instead of flattening it to
                // the generic load failure, e.g. a local file removed after input
                // validation.
                if let appFailure = error as? AppFailure {
                    self.fail(.loadFailed, message: appFailure.message)
                    return
                }
                let reason = (error as? PreparationFailure)?.reason ?? (error as? ResolutionFailure)?.reason
                    ?? MediaDiagnostics.reason(for: error, fallback: .loadFailed)
                self.preparationTrace?.failed(error)
                self.assetErrorCode = (error as NSError).code
                self.assetFailureErrors = MediaDiagnostics.numericErrors(for: error)
                self.fail(reason)
            }
        }
        drainingLoads[id] = loadTask
        if !resolving { scheduleLoadTimeout(id: id) }
    }

    func submitHTTPLogin(id: UUID, username: String, password: String) {
        guard let request = httpLoginRequest, request.id == id, !username.isEmpty, httpLoginContinuation != nil else { return }
        let continuation = httpLoginContinuation
        httpLoginContinuation = nil
        var pending = request; pending.submitting = true; pending.username = username; httpLoginRequest = pending
        continuation?.resume(returning: HTTPLoginCredentials(challenge: request.challenge, username: username, password: password))
    }

    func cancelHTTPLogin(id: UUID) {
        guard httpLoginRequest?.id == id else { return }
        stop()
    }

    private func clearHTTPLogin() {
        let continuation = httpLoginContinuation
        httpLoginContinuation = nil; httpLoginRequest = nil
        continuation?.resume(throwing: CancellationError())
    }

    private func authenticatedURL(for url: URL, generation id: UUID) async throws -> URL {
        if let authenticatedMedia, authenticatedMedia.source == url, let relayURL = authenticatedMedia.url { return relayURL }
        guard !url.isFileURL,
              WebsiteService.service(for: url) == nil || SourceResolver.isDirectMediaHint(url),
              let checkHTTPAuthentication else { return url }
        var challenge: HTTPLoginChallenge?
        do { challenge = try await checkHTTPAuthentication(url, nil) }
        catch is CancellationError { throw CancellationError() }
        catch let failure as HTTPLoginFailure { throw failure }
        catch { return url } // Native loading still diagnoses ordinary network failures.
        var retry = false
        while let required = challenge {
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            timeoutTask?.cancel()
            let credentials = try await withCheckedThrowingContinuation { continuation in
                httpLoginContinuation = continuation
                httpLoginRequest = HTTPLoginRequest(challenge: required, retry: retry, username: httpLoginRequest?.username ?? "")
                refresh()
            }
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            scheduleLoadTimeout(id: id)
            challenge = try await checkHTTPAuthentication(url, credentials)
            if challenge == nil {
                let relay = try await HTTPMediaRelay.start(source: url, credentials: credentials)
                guard !Task.isCancelled, generation == id else { relay.stop(); throw CancellationError() }
                httpLoginRequest = nil
                authenticatedMedia = relay
                guard let relayURL = relay.url else { relay.stop(); throw HTTPLoginFailure.unavailable }
                return relayURL
            }
            retry = true
        }
        return url
    }

    private func scheduleLoadTimeout(id: UUID) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, self.generation == id, self.loading else { return }
            self.loadTask?.cancel()
            self.fail(.loadFailed, message: "Loading timed out. Check the source and connection, then try again.")
        }
    }

    func play() throws {
        guard failure == nil, let item = mediaItem else {
            throw AppFailure(.playbackFailed, failure ?? "Load a video first.")
        }
        guard item.status == .readyToPlay, !loading else {
            throw AppFailure(.unsupportedOperation, "The video is still loading.")
        }
        guard !probing && !probeRestoring else {
            throw AppFailure(.unsupportedOperation, "Wait for the receiver connection to finish.")
        }
        guard pendingResumePosition == nil || probeRestoreFailed else {
            throw AppFailure(.unsupportedOperation, "Wait for the playback position to be restored.")
        }
        guard playbackOutputAvailable else {
            throw AppFailure(.routeRequired, "Choose a video receiver using the AirPlay button, then press Play.")
        }
        if pendingSeek != nil {
            seekPlayWhenReady = true
            playbackRequested = true
            refresh()
            return
        }
        if probeRestoreFailed {
            // A slow route handoff can exhaust the automatic retry window.
            // Play retries the rewind and starts only after it is confirmed.
            playWhenReady = true
            restoreProbePosition()
            refresh()
            return
        }
        cancelProbe(restorePosition: true)
        notice = nil
        if ended {
            guard let start = snapshot.seekableRanges.first?.start else {
                throw AppFailure(.unsupportedOperation, "Load the video again to replay it.")
            }
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600))
            ended = false
        }
        hasPlayed = true
        playbackRequested = true
        player.isMuted = false
        player.play()
        refresh()
    }

    func pause() {
        heldSeek?.cancel()
        cancelEnhancement()
        if waitingScreen.isActive { stop(); return }
        liveFollowRequested = false
        mediaItem?.automaticallyPreservesTimeOffsetFromLive = false
        playWhenReady = false
        waitsForAutoplayReceiver = false
        seekPlayWhenReady = false
        replacementPlayTask?.cancel(); replacementPlayTask = nil
        pendingAutoplaySeek = false
        autoplayRouteTask?.cancel(); autoplayRouteTask = nil
        autoplayRouteDeadline = nil
        playbackRequested = false
        probeWhenReady = false
        cancelProbe(restorePosition: true)
        player.pause()
        checkpointHistory(force: true)
        refresh()
    }

    func stop() {
        resetItem()
        title = "No video loaded"
        notice = nil
        refresh()
    }

    var repeatMode: MPRepeatType { queue?.repeatMode ?? .off }
    var shuffleEnabled: Bool { queue?.shuffled != nil }

    @discardableResult
    func setRepeat(_ mode: MPRepeatType) -> MPRemoteCommandHandlerStatus {
        guard queue != nil, [.off, .one, .all].contains(mode) else { return .commandFailed }
        cancelUpcoming()
        queue?.repeatMode = mode
        refresh()
        updateNowPlaying()
        return .success
    }

    @discardableResult
    func setShuffle(_ mode: MPShuffleType) -> MPRemoteCommandHandlerStatus {
        guard let queue, mode == .off || mode == .items else { return .commandFailed }
        guard shuffleEnabled != (mode == .items) else { return .success }
        cancelUpcoming()
        self.queue?.shuffled = mode == .items
            ? [queue.currentIndex] + queue.entries.indices.filter { $0 != queue.currentIndex }.shuffled() : nil
        refresh()
        updateNowPlaying()
        return .success
    }

    func previous() throws {
        guard let queue, queue.hasPrevious, let index = queue.adjacent(to: queue.currentIndex, direction: -1) else {
            throw AppFailure(.unsupportedOperation, "There is no previous playlist item.")
        }
        let autoplay = autoplayVideos || replacementAutoplay
        loadQueueItem(at: index, direction: -1, autoplay: autoplay,
                      waitForReceiver: autoplayVideos && !playbackOutputAvailable)
    }

    func next() throws {
        guard let queue, queue.hasNext, let index = queue.adjacent(to: queue.currentIndex, direction: 1) else {
            throw AppFailure(.unsupportedOperation, "There is no next playlist item.")
        }
        let autoplay = autoplayVideos || replacementAutoplay
        loadQueueItem(at: index, direction: 1, autoplay: autoplay,
                      waitForReceiver: autoplayVideos && !playbackOutputAvailable)
    }

    func selectQueueItem(at index: Int) throws {
        guard let queue, queue.entries.indices.contains(index), queue.entries[index].url != nil else {
            throw AppFailure(.invalidRequest, "This queue item is no longer available.")
        }
        if index == queue.currentIndex, snapshot.state != .idle { return }
        let autoplay = autoplayVideos || replacementAutoplay
        loadQueueItem(at: index, direction: index < queue.currentIndex ? -1 : 1, autoplay: autoplay,
                      waitForReceiver: autoplayVideos && !playbackOutputAvailable)
    }

    private func loadQueueItem(at requestedIndex: Int, direction: Int, autoplay: Bool,
                               attemptsRemaining: Int? = nil, waitForReceiver: Bool = false) {
        guard var queue else { return }
        var attempts = attemptsRemaining ?? queue.entries.count
        var index = requestedIndex
        var skippedTitles: [String] = []
        while attempts > 0, queue.entries.indices.contains(index), queue.entries[index].url == nil {
            queue.skipped.insert(index)
            skippedTitles.append(queue.entries[index].title)
            index = queue.adjacent(to: index, direction: direction) ?? -1
            attempts -= 1
        }
        guard attempts > 0, queue.entries.indices.contains(index), let url = queue.entries[index].url else {
            self.queue = queue
            resetItem(preserveQueue: true)
            title = queue.title
            notice = skippedTitles.isEmpty ? "No more playable playlist items." : "Skipped unavailable items. No more playable playlist items."
            refresh()
            return
        }
        queue.currentIndex = index
        self.queue = queue
        queueDirection = direction
        queueAttemptsRemaining = attempts
        if !skippedTitles.isEmpty { notice = InterfaceCopy.skippedPlaylistItems(skippedTitles.count) }
        startLoad(url, preservingQueue: true, autoplay: autoplay, waitForReceiver: waitForReceiver,
                  titleOverride: queue.entries[index].title, recordHistory: true)
    }

    func seek(_ seconds: Double) throws {
        try seek(seconds, followingLive: false)
    }

    private func seek(_ seconds: Double, followingLive: Bool) throws {
        guard !snapshot.isLive || LivePolicy.supportsTimeShift(snapshot) else {
            throw AppFailure(.unsupportedOperation, "This live stream does not currently offer a rewind window.")
        }
        try MediaInput.validateSeek(seconds, ranges: snapshot.seekableRanges)
        guard !loadInProgress, failure == nil, mediaItem?.status == .readyToPlay else {
            throw AppFailure(.unsupportedOperation, "Wait for a video to finish loading before seeking.")
        }
        guard !probing && !probeRestoring else {
            throw AppFailure(.unsupportedOperation, "Wait for the receiver connection to finish.")
        }
        guard playbackOutputAvailable else {
            throw AppFailure(.routeRequired, "Choose a video receiver first.")
        }
        cancelEnhancement()
        liveFollowRequested = followingLive
        configureLivePlayback()
        ended = false
        seekPreparationTask?.cancel()
        seekTimeoutTask?.cancel()
        seekPlayWhenReady = pendingSeek != nil ? seekPlayWhenReady : (playbackRequested || player.rate > 0)
        replacementPlayTask?.cancel(); replacementPlayTask = nil
        playWhenReady = false
        pendingSeek = seconds
        seekPreparationReady = false
        seekNativeFinished = nil
        let id = generation
        let requestID = UUID()
        seekID = requestID
        notice = nil
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        seekTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.generation == id, self.seekID == requestID else { return }
            self.seekPreparationTask?.cancel(); self.seekPreparationTask = nil
            self.seekID = nil; self.pendingSeek = nil; self.seekPlayWhenReady = false
            self.playbackRequested = false
            self.player.currentItem?.cancelPendingSeeks()
            self.notice = "The seek has not completed. Try the position again or press Play."
            self.refresh()
        }
        let prepared = preparedMedia
        seekPreparationTask = Task { [weak self] in
            do {
                try await prepared?.prepareSeek(at: seconds)
                try Task.checkCancellation()
                guard let self, self.generation == id, self.seekID == requestID else { return }
                self.seekPreparationTask = nil
                self.seekPreparationReady = true
                self.finishRequestedSeek(generation: id, request: requestID)
            } catch {
                guard let self, !Task.isCancelled, self.generation == id, self.seekID == requestID else { return }
                self.seekTimeoutTask?.cancel(); self.seekTimeoutTask = nil
                self.seekPreparationTask = nil; self.seekID = nil; self.pendingSeek = nil
                self.seekPlayWhenReady = false
                self.playbackRequested = false
                self.notice = "Could not prepare the requested position. Try the seek again."
                self.refresh()
            }
        }
        issueRequestedSeek(seconds, generation: id, request: requestID)
        refresh()
    }

    private func issueRequestedSeek(_ seconds: Double, generation id: UUID, request requestID: UUID) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.generation == id, self.seekID == requestID else { return }
                self.seekNativeFinished = finished
                self.finishRequestedSeek(generation: id, request: requestID)
            }
        }
    }

    private func finishRequestedSeek(generation id: UUID, request requestID: UUID) {
        guard generation == id, seekID == requestID, let finished = seekNativeFinished,
              !finished || seekPreparationReady else { return }
        let resume = seekPlayWhenReady
        cancelSeekWork()
        if finished {
            probeRestoreFailed = false
            if resume {
                playWhenReady = true
                playbackRequested = true
                beginReplacementPlayback()
            }
        } else {
            playbackRequested = false
            notice = "The seek was interrupted. Try the position again."
        }
        refresh()
    }

    private func cancelSeekWork() {
        seekPreparationTask?.cancel(); seekPreparationTask = nil
        seekTimeoutTask?.cancel(); seekTimeoutTask = nil
        pendingSeek = nil; seekID = nil; seekPlayWhenReady = false
        seekPreparationReady = false; seekNativeFinished = nil
    }

    /// Accumulate rapid skips from the latest request, within prepared/seekable media.
    func skip(by seconds: Double) throws {
        guard seconds.isFinite else { throw AppFailure(.invalidRequest, "Use a finite seek interval.") }
        guard let target = PlaybackPolicy.skipTarget(snapshot, by: seconds, position: pendingSeek) else {
            throw AppFailure(.unsupportedOperation, "The requested position is outside the currently seekable window.")
        }
        try seek(target)
    }

    func goLive() throws {
        guard snapshot.isLive, let range = snapshot.seekableRanges.last else {
            throw AppFailure(.unsupportedOperation, "This video is not a live stream.")
        }
        let preferred = finite(mediaItem?.recommendedTimeOffsetFromLive.seconds ?? .nan) ?? 0
        try seek(max(range.start, range.end - preferred), followingLive: true)
    }

    private func configureLivePlayback() {
        guard let item = mediaItem else { return }
        let live = failure == nil && item.status == .readyToPlay && (selectedSource?.isLive == true || LivePolicy.isLive(
            sourceDuration: preparedMedia?.sourceDuration, itemDurationIndefinite: item.duration.isIndefinite))
        item.automaticallyPreservesTimeOffsetFromLive = live && liveFollowRequested
        if live, let offset = finite(item.recommendedTimeOffsetFromLive.seconds), offset >= 0,
           item.configuredTimeOffsetFromLive.seconds != offset {
            item.configuredTimeOffsetFromLive = item.recommendedTimeOffsetFromLive
        }
    }

    /// The picker is usable without media. Remember the interaction so a later
    /// ready item can establish the route without reopening the picker. Opening
    /// the picker is not evidence that the user selected a receiver.
    func pickerWillOpen() {
        guard !localDebugPlayback else { return }
        if showReceiverWaitingScreen && mediaItem == nil && !loadInProgress && failure == nil {
            waitingScreen.start()
        }
        hasOpenedPicker = true
        pickerIsOpen = true
        probeWhenReady = !playbackOutputAvailable
        // Reopening during a negotiation restarts the picker window so a
        // receiver chosen in this presentation is not cancelled by the previous
        // dismissal's shorter deadline.
        if probing { scheduleProbeTimeout(seconds: Self.pickerOpenProbeTimeout) }
        refresh()
    }

    private func beginProbeIfReady() {
        guard !localDebugPlayback else { return }
        guard probeWhenReady, player.status == .readyToPlay, player.currentItem === mediaItem,
              mediaItem?.status == .readyToPlay, !loading, !probeRestoring,
              pendingResumePosition == nil else { return }
        if failure != nil {
            probeWhenReady = false
            return
        }
        guard !probing else { return }
        probeWhenReady = false
        // Opening the picker on an active route must not pause or rewind playback.
        guard !playbackOutputAvailable else { return }
        if !probeRestoreFailed {
            let finiteAutoplay = pendingAutoplaySeek && selectedSource?.isLive != true
                && (preparedMedia?.sourceDuration != nil || finite(mediaItem?.duration.seconds ?? .nan) != nil)
            probePosition = finiteAutoplay ? 0 : (finite(player.currentTime().seconds) ?? 0)
        }
        probing = true
        probeID = UUID()
        let negotiationID = probeID
        player.isMuted = true
        let id = generation
        player.preroll(atRate: 1) { [weak self] finished in
            Task { @MainActor in
                guard finished, let self, self.generation == id,
                      self.probeID == negotiationID, self.probing else { return }
                if self.playbackOutputAvailable {
                    self.finishProbeIfReady()
                } else {
                    // Preroll only buffers; a muted playback request is needed
                    // to negotiate the selected AirPlay video route.
                    self.player.play()
                }
            }
        }
        scheduleProbeTimeout(seconds: pickerIsOpen ? Self.pickerOpenProbeTimeout : Self.routeProbeTimeout)
    }

    private func finishProbeIfReady() {
        guard probing, playbackOutputAvailable else { return }
        cancelProbe(restorePosition: true)
        refresh()
    }

    func pickerDidClose() {
        pickerIsOpen = false
        guard probing else { return }
        if playbackOutputAvailable {
            finishProbeIfReady()
        } else {
            // The user returned without an active route. Stop the muted
            // negotiation promptly and surface feedback rather than leaving the
            // controller on "Connecting to AirPlay…" until the route timeout.
            scheduleProbeTimeout(seconds: Self.pickerDismissalGrace)
        }
    }

    private func scheduleProbeTimeout(seconds: Double) {
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.probing else { return }
            self.cancelProbe(restorePosition: true)
            // A picker opening without a chosen route must not trigger another
            // negotiation on every later source or enhancement change.
            self.hasOpenedPicker = false
            self.notice = "No video receiver connected. Use AirPlay to choose a TV, then try again."
            self.refresh()
        }
    }

    private func cancelProbe(restorePosition: Bool) {
        // A receiver-side Pause can arrive while the seek is in flight. Do not
        // invalidate that rewind and expose Play before it actually completes.
        if probeRestoring && restorePosition {
            player.pause()
            return
        }
        probeID = UUID()
        probeTask?.cancel()
        probeTask = nil
        probeRestoreTask?.cancel()
        probeRestoreTask = nil
        probeRestoreSeekID = nil
        probeRestoreSeekFinished = nil
        probeRestoring = false
        player.cancelPendingPrerolls()
        guard probing else { return }
        probing = false
        player.pause()
        if restorePosition, player.currentItem?.status == .readyToPlay {
            restoreProbePosition()
        }
    }

    private func restoreProbePosition() {
        probeRestoreTask?.cancel()
        probeRestoring = true
        probeRestoreFailed = false
        player.isMuted = true
        player.pause()
        let id = generation
        let restoreID = probeID
        let position = CMTime(seconds: probePosition, preferredTimescale: 600)
        probeRestoreTask = Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(self?.changingSource == true ? 60 : 20))
            while !Task.isCancelled, clock.now < deadline {
                guard let self, self.generation == id, self.probeID == restoreID,
                      self.probeRestoring else { return }
                let requestID = UUID()
                self.probeRestoreSeekID = requestID
                self.probeRestoreSeekFinished = nil
                self.player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                    Task { @MainActor in
                        guard let self, self.generation == id, self.probeID == restoreID,
                              self.probeRestoring, self.probeRestoreSeekID == requestID else { return }
                        self.probeRestoreSeekFinished = finished
                    }
                }
                // External playback becomes active before the receiver is
                // necessarily ready for transport commands. Retry interrupted
                // or unanswered seeks, and verify the actual paused clock.
                let attemptDeadline = min(deadline, clock.now.advanced(by: .seconds(3)))
                repeat {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard self.generation == id, self.probeID == restoreID,
                          self.probeRestoring else { return }
                    if self.player.rate != 0 || self.player.timeControlStatus != .paused {
                        self.player.pause()
                    }
                    if self.probeRestoreSeekFinished == true,
                       let actual = self.finite(self.player.currentTime().seconds),
                       abs(actual - position.seconds) < 0.1,
                       self.player.rate == 0, self.player.timeControlStatus == .paused {
                        self.probeRestoring = false
                        self.pendingResumePosition = nil
                        self.loadPreferences?.resumePosition = nil
                        if abs(position.seconds) < 0.1 { self.pendingAutoplaySeek = false }
                        self.probeRestoreSeekID = nil
                        self.probeRestoreTask = nil
                        if self.playbackOutputAvailable {
                            self.notice = "Connected. Press Play when you’re ready."
                        }
                        self.refresh()
                        return
                    }
                    if self.probeRestoreSeekFinished == false { break }
                } while clock.now < attemptDeadline
            }
            guard !Task.isCancelled, let self, self.generation == id,
                  self.probeID == restoreID, self.probeRestoring else { return }
            self.probeRestoring = false
            self.probeRestoreSeekID = nil
            self.probeRestoreTask = nil
            self.probeRestoreFailed = true
            self.playWhenReady = false
            self.notice = "Could not restore the playback position yet. Press Play to retry."
            self.refresh()
        }
    }

    private func stopPreparedMedia() {
        guard let prepared = preparedMedia else { return }
        preparedMedia = nil
        drain(prepared)
    }

    private func stopRetiredPreparedMedia() {
        guard let retired = retiredPreparedMedia else { return }
        retiredPreparedMedia = nil
        drain(retired)
    }

    /// Stops a delivery and keeps its producer tracked until it has exited.
    private func drain(_ prepared: PreparedMedia) {
        prepared.stop()
        let id = UUID()
        drainingLoads[id] = Task { [weak self] in
            await prepared.waitForProducer()
            self?.drainingLoads.removeValue(forKey: id)
        }
    }

    /// Deliveries kept alive only while AVPlayer still retains the replaced item.
    private var hasRetiredDelivery: Bool {
        retiredSharePlayback != nil || retiredPreparedMedia != nil || retiredAuthenticatedMedia != nil || retiredVariantMediaRelay != nil
    }

    private func releaseRetiredDelivery() {
        stopRetiredPreparedMedia()
        retiredAuthenticatedMedia?.stop(); retiredAuthenticatedMedia = nil
        retiredSharePlayback?.stop(); retiredSharePlayback = nil
        retiredVariantMediaRelay?.stop(); retiredVariantMediaRelay = nil
    }

    private func detachItemObservers() {
        stopDeliveryMonitor()
        itemObservations.removeAll()
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications.removeAll()
    }

    /// A ready AirPlay route may ignore Play during item replacement. Keep
    /// intent until playback is observed, retrying paused replies only.
    private func beginReplacementPlayback() {
        guard replacementPlayTask == nil else { return }
        let id = generation
        player.isMuted = false
        player.play()
        replacementPlayTask = Task { [weak self] in
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(30))
            var retryAt = clock.now.advanced(by: .seconds(1))
            defer {
                if let self, self.generation == id { self.replacementPlayTask = nil }
            }
            while !Task.isCancelled, clock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, self.generation == id, self.playWhenReady,
                      self.failure == nil else { return }
                if self.playbackOutputAvailable, self.player.timeControlStatus == .playing {
                    self.playWhenReady = false
                    self.refresh()
                    return
                }
                if self.playbackOutputAvailable, self.player.timeControlStatus == .paused,
                   clock.now >= retryAt {
                    self.player.isMuted = false
                    self.player.play()
                    retryAt = clock.now.advanced(by: .seconds(1))
                }
                self.refresh()
            }
            guard !Task.isCancelled, let self, self.generation == id, self.playWhenReady else { return }
            self.playWhenReady = false
            self.playbackRequested = false
            self.player.pause()
            self.notice = "The receiver has not resumed playback. Press Play to retry."
            self.refresh()
        }
    }

    private func resetItem(keepPlayerItem: Bool = false, preserveQueue: Bool = false) {
        heldSeek?.cancel()
        cancelUpcoming()
        player.defaultRate = 1
        checkpointHistory(force: true)
        playbackHistoryID = nil
        lastHistoryCheckpoint = nil
        if let resource = sharePlayback {
            if keepPlayerItem, mediaItem != nil, player.currentItem === mediaItem {
                retiredSharePlayback?.stop(); retiredSharePlayback = resource
            } else { resource.stop() }
            sharePlayback = nil
        }
        metricsObserver?.cancel(); metricsObserver = nil
        liveFollowRequested = true
        mediaItem?.automaticallyPreservesTimeOffsetFromLive = false
        timelinePreviews.reset()
        nowPlayingArtwork.cancel()
        nowPlayingLanguages = NowPlayingLanguages()
        diagnosticsFormatTask?.cancel(); diagnosticsFormatTask = nil
        failureLogTask?.cancel(); failureLogTask = nil
        diagnosticsCache = nil; diagnosticsCacheItem = nil
        diagnosticsCacheStatus = nil; diagnosticsCacheTime = nil
        pendingHistoryURL = nil
        waitingScreen.stop(keepingItemForReplacement: keepPlayerItem)
        clearHTTPLogin()
        selectedIPTVChannelID = nil
        if let relay = variantMediaRelay {
            if keepPlayerItem, mediaItem != nil, player.currentItem === mediaItem {
                retiredVariantMediaRelay?.stop(); retiredVariantMediaRelay = relay
            } else { relay.stop() }
            variantMediaRelay = nil
        }
        if let authenticatedMedia {
            if keepPlayerItem, mediaItem != nil, player.currentItem === mediaItem {
                retiredAuthenticatedMedia?.stop(); retiredAuthenticatedMedia = authenticatedMedia
            } else { authenticatedMedia.stop() }
            self.authenticatedMedia = nil
        }
        let installedPrepared = preparedMedia != nil && mediaItem != nil && player.currentItem === mediaItem
        generation = UUID()
        cancelEnhancement()
        loadTask?.cancel(); loadTask = nil
        sampledVideo = nil
        sampleInspectionStatus = nil
        hlsVariants = nil; hlsVariantCount = nil
        preparationInputRelay?.stop(); preparationInputRelay = nil
        lastLivePipeline = nil
        lastFailureDiagnostics = nil
        preparationTrace = nil
        loadingLiveChannel = false
        assetErrorCode = nil
        assetFailureErrors = nil
        loadingAsset?.cancelLoading(); loadingAsset = nil
        timeoutTask?.cancel(); timeoutTask = nil
        cancelProbe(restorePosition: false)
        player.isMuted = true
        player.pause()
        detachItemObservers()
        mediaItem = nil
        cancelSeekWork()
        loadPreferences = nil
        probeWhenReady = false
        pickerIsOpen = false
        // Keep the previous delivery URL valid while AVPlayer retains its item.
        // Cancel any expensive conversion immediately; release the server only
        // after the replacement item is installed (or loading fails/stops).
        if keepPlayerItem, installedPrepared, let prepared = preparedMedia {
            stopRetiredPreparedMedia()
            prepared.onFailure = nil
            prepared.cancelProduction()
            retiredPreparedMedia = prepared
            preparedMedia = nil
        } else if keepPlayerItem {
            stopPreparedMedia()
        } else {
            player.replaceCurrentItem(with: nil)
            stopPreparedMedia()
            releaseRetiredDelivery()
        }
        loading = false; resolving = false; preparing = false; websiteURL = nil; retriedResolution = false
        selectedSource = nil
        inspectedSourceHeight = nil
        selectedQuality = nil
        videoEnhancement = .original
        enhancementOutput4K = false
        originalSourceURL = nil
        sourceCandidates = []
        sourceChoice = nil
        selectedNativeAudioID = nil
        nativeAudioGroup = nil
        nativeAudioTitles = [:]
        nativeSubtitleGroup = nil
        nativeSubtitleTitles = [:]
        subtitlePreference = nil
        audioProcessing = AudioProcessingOptions()
        recognizeImageSubtitles = false
        externalSubtitles = nil
        changingSource = false
        sourceOptionsGeneration = UUID()
        actualPlaybackPath = nil
        observedPlaying = false
        ended = false; hasPlayed = false; failure = nil; failureReason = nil; playbackErrorDismissed = false
        playWhenReady = false
        waitsForAutoplayReceiver = false
        pendingAutoplaySeek = false
        replacementPlayTask?.cancel(); replacementPlayTask = nil
        replacingReceiverItem = false
        keepReceiverOnFailure = false
        autoplayRouteTask?.cancel(); autoplayRouteTask = nil
        autoplayRouteDeadline = nil
        playbackRequested = false
        pendingInitialSeek = false
        pendingResumePosition = nil
        probeRestoreFailed = false
        hasAudio = nil
        hasVideo = false
        wasExternal = playbackOutputAvailable
        if !preserveQueue {
            queue = nil
            queueAttemptsRemaining = 0
        }
    }

    private func fail(_ reason: MediaFailureReason, message: String? = nil, advancingQueue: Bool = true,
                      errorCode: Int? = nil, errors: [MediaErrorCode]? = nil) {
        // A producer failure may cancel an in-flight asset load. Preserve the
        // original diagnosis when that cancellation subsequently reports back.
        guard failure == nil else { return }
        // A stale signed source may fail during initial loading. Resolve once more,
        // still paused. Never restart established playback or retry indefinitely.
        if reason == .sourceUnavailable, let websiteURL, !retriedResolution, !hasPlayed {
            startLoad(websiteURL, retry: true, preservingQueue: queue != nil,
                      autoplay: replacementAutoplay, titleOverride: queue.map { $0.entries[$0.currentIndex].title },
                      sourceChoice: sourceChoice, changingSource: changingSource, preferences: loadPreferences)
            return
        }
        if enableCompatibilityFallback, prepareSource != nil, let selectedSource,
           let remuxFallback = MediaSelector.remuxFallback(for: selectedSource, reason: reason, hasPlayed: hasPlayed) {
            // Prefer the best available remux presentation over remuxing the
            // failed native URL, so a fallback is not stuck at the low-quality
            // direct stream.
            let fallback = sourceChoice == nil && !selectedSource.isLive
                ? (MediaSelector.bestRemuxFallback(from: sourceCandidates, policy: .avoidVideo)
                   ?? remuxFallback)
                : remuxFallback
            startLoad(originalSourceURL ?? selectedSource.url, retry: retriedResolution, fallback: fallback,
                      preservingQueue: queue != nil, autoplay: replacementAutoplay,
                      titleOverride: title, sourceChoice: sourceChoice, changingSource: changingSource,
                      preferences: loadPreferences)
            notice = "Preparing a compatible stream for AirPlay."
            return
        }
        if advancingQueue, reason != .signInRequired, !changingSource, sourceChoice == nil,
           var queue, queueAttemptsRemaining > 1 {
            queue.skipped.insert(queue.currentIndex)
            let failedTitle = queue.entries[queue.currentIndex].title
            let nextIndex = queue.adjacent(to: queue.currentIndex, direction: queueDirection) ?? -1
            self.queue = queue
            notice = "Skipped “\(failedTitle)” because it could not be played."
            loadQueueItem(at: nextIndex, direction: queueDirection, autoplay: replacementAutoplay,
                          attemptsRemaining: queueAttemptsRemaining - 1)
            return
        }
        heldSeek?.cancel()
        cancelUpcoming()
        let restoreWaitingScreen = !localDebugPlayback && showReceiverWaitingScreen && keepReceiverOnFailure
        captureLivePipeline()
        var terminalDiagnostics = snapshot.diagnostics ?? PlaybackDiagnostics()
        terminalDiagnostics.livePipeline = lastLivePipeline
        terminalDiagnostics.preparation = preparationTrace?.snapshot
        terminalDiagnostics.sampledVideo = sampledVideo
        terminalDiagnostics.sampleInspectionStatus = sampleInspectionStatus
        terminalDiagnostics.assetErrorCode = assetErrorCode
        terminalDiagnostics.itemErrorCode = (mediaItem?.error as NSError?)?.code ?? errorCode
        terminalDiagnostics.failureErrors = errors ?? assetFailureErrors ?? MediaDiagnostics.numericErrors(for: mediaItem?.error)
        lastFailureDiagnostics = terminalDiagnostics
        failureLogTask?.cancel()
        if let item = mediaItem {
            let id = generation
            failureLogTask = Task { [weak self] in
                let logs = await MediaDiagnostics.playerLogs(for: item)
                guard !Task.isCancelled, let self, self.generation == id, self.failure != nil else { return }
                self.failureLogTask = nil
                self.lastFailureDiagnostics?.errorStatusCodes = logs.errorStatusCodes
                self.refresh()
            }
        }
        resolving = false
        preparing = false
        cancelProbe(restorePosition: false)
        loading = false
        clearHTTPLogin()
        authenticatedMedia?.stop(); authenticatedMedia = nil
        sharePlayback?.stop(); sharePlayback = nil
        variantMediaRelay?.stop(); variantMediaRelay = nil
        failureReason = reason
        failure = message ?? reason.message
        timelinePreviews.reset()
        nowPlayingArtwork.cancel()
        metricsObserver?.cancel()
        mediaItem?.automaticallyPreservesTimeOffsetFromLive = false
        playbackErrorDismissed = false
        cancelEnhancement()
        loadTask?.cancel(); loadTask = nil
        sampledVideo = nil
        sampleInspectionStatus = nil
        preparationInputRelay?.stop(); preparationInputRelay = nil
        cancelSeekWork()
        playWhenReady = false
        playbackRequested = false
        replacementPlayTask?.cancel(); replacementPlayTask = nil
        player.isMuted = true
        autoplayRouteTask?.cancel(); autoplayRouteTask = nil
        autoplayRouteDeadline = nil
        pendingAutoplaySeek = false
        player.pause()
        timeoutTask?.cancel()
        if !restoreWaitingScreen { player.replaceCurrentItem(with: nil) }
        releaseRetiredDelivery()
        loadingAsset?.cancelLoading(); loadingAsset = nil
        mediaItem = nil
        detachItemObservers()
        stopPreparedMedia()
        if restoreWaitingScreen { waitingScreen.start() }
        refresh()
    }

    private func finite(_ number: Double) -> Double? { number.isFinite && number >= 0 ? number : nil }

    private func seekRanges(_ ranges: [NSValue]) -> [SeekRange] {
        ranges.compactMap {
            let range = $0.timeRangeValue
            guard let start = finite(range.start.seconds),
                  let end = finite(CMTimeRangeGetEnd(range).seconds), end > start else { return nil }
            return SeekRange(start: start, end: end)
        }
    }

    private func metadataTitle(from asset: AVURLAsset) async -> String? {
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        let candidates = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
        guard let first = candidates.first,
              let value = try? await first.load(.stringValue) else { return nil }
        let cleaned = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : String(result.prefix(200))
    }

    private func captureLivePipeline() {
        guard preparedMedia != nil || preparationInputRelay != nil || sharePlayback?.diagnostics != nil else { return }
        var result = preparedMedia?.liveDiagnostics ?? LivePipelineDiagnostics()
        if let relay = preparationInputRelay?.diagnostics ?? sharePlayback?.diagnostics {
            result.relayActiveStreams = relay.relayActiveStreams
            result.relayFinishedStreams = relay.relayFinishedStreams
            result.relayReceivedBytes = relay.relayReceivedBytes
            result.relayPeakBufferBytes = relay.relayPeakBufferBytes
            result.relayLastErrorCode = relay.relayLastErrorCode
            result.relayBufferLimitClosures = relay.relayBufferLimitClosures
            result.relayEOFClosures = relay.relayEOFClosures
            result.relayManifestResponses = relay.relayManifestResponses
            result.relayManifestEndLists = relay.relayManifestEndLists
            result.relayManifestVODs = relay.relayManifestVODs
            result.relayManifestSequence = relay.relayManifestSequence
            result.relayHTTPFailures = relay.relayHTTPFailures
            result.relayLastHTTPStatus = relay.relayLastHTTPStatus
        }
        lastLivePipeline = result
    }

    func refresh() {
        if player.status == .failed, !observations.isEmpty { recoverFailedPlayer(); return }
        defer { playbackLog.record(snapshot, session: generation) }
        captureLivePipeline()
        waitingScreen.reconcile()
        if waitingScreen.isActive {
            var next = PlaybackSnapshot()
            next.receiverWaiting = true
            next.externalPlaybackActive = playbackOutputAvailable
            next.state = next.externalPlaybackActive ? .idle : .connecting
            next.title = "Ready to play"
            if let failure {
                next.state = .failed
                next.title = title
                next.error = playbackErrorDismissed ? nil : failure
                next.errorReason = failureReason
            }
            next.allowVideoConversion = allowVideoConversion
            if let lastFailureDiagnostics {
                next.diagnostics = lastFailureDiagnostics
            } else if let lastLivePipeline {
                var diagnostics = PlaybackDiagnostics()
                diagnostics.livePipeline = lastLivePipeline
                next.diagnostics = diagnostics
            }
            wasExternal = next.externalPlaybackActive
            if snapshot != next { snapshot = next; updateNowPlaying() }
            updateSleepActivity()
            return
        }
        // Receiver-side controls must not resume a retained old item or a new
        // item whose video tracks are still being confirmed.
        if (mediaItem == nil || loading || failure != nil) && player.currentItem != nil {
            player.isMuted = true
            // A zero-rate item can still be waiting for initial buffering.
            // Reissuing Pause in that state interrupts the AirPlay handoff;
            // stop actual playback without cancelling each buffering attempt.
            if player.rate != 0 { player.pause() }
        }
        let external = playbackOutputAvailable
        if external {
            waitsForAutoplayReceiver = false
            autoplayRouteTask?.cancel(); autoplayRouteTask = nil
            autoplayRouteDeadline = nil
        } else if playWhenReady, !waitsForAutoplayReceiver, autoplayRouteTask == nil,
                  !changingSource || (!loadInProgress && pendingResumePosition == nil && !probeRestoring) {
            // AVPlayer can briefly drop its external flag while replacing an
            // item. Preserve the explicit request for a bounded handoff grace,
            // then require another user action if the receiver does not return.
            // A quality switch starts that grace after preparation and seek
            // restoration, so encoding time cannot consume its play intent.
            let id = generation
            let deadline = autoplayRouteDeadline ?? ContinuousClock.now.advanced(by: .seconds(30))
            autoplayRouteDeadline = deadline
            autoplayRouteTask = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                guard let self, self.generation == id, self.playWhenReady,
                      !self.playbackOutputAvailable else { return }
                self.pause()
                self.notice = "The receiver did not reconnect. Choose a receiver using AirPlay, then press Play."
                self.refresh()
            }
        }
        if wasExternal && !external {
            heldSeek?.cancel()
            playbackRequested = false
            player.isMuted = true
            player.pause()
            if !loading && !playWhenReady { pendingAutoplaySeek = false }
            cancelSeekWork()
            if mediaItem != nil && failure == nil && !loading && !probeWhenReady {
                notice = "AirPlay disconnected. Choose a receiver to continue."
            }
        }
        wasExternal = external
        if probing && external { finishProbeIfReady() }
        if probeRestoring || (probeRestoreFailed && !probing) {
            player.isMuted = true
            if player.rate != 0 || player.timeControlStatus != .paused { player.pause() }
        }
        if !external && !probing {
            player.isMuted = true
            if player.rate != 0 { player.pause() }
        }
        let item = mediaItem
        // A receiver may pause AVPlayer without sending a remote command.
        if external, item?.status == .readyToPlay, !loadInProgress, failure == nil,
           !probing, !probeRestoring, !probeRestoreFailed, pendingSeek == nil,
           pendingResumePosition == nil, !ended {
            if player.timeControlStatus == .playing {
                observedPlaying = true
                playbackRequested = true
            } else if observedPlaying, player.timeControlStatus == .paused, player.rate == 0 {
                heldSeek?.cancel()
                observedPlaying = false
                playWhenReady = false
                replacementPlayTask?.cancel()
                replacementPlayTask = nil
                playbackRequested = false
                liveFollowRequested = false
                item?.automaticallyPreservesTimeOffsetFromLive = false
                checkpointHistory(force: true)
            }
        } else { observedPlaying = false }
        if let item, let target = preparedMedia?.forwardBufferDuration,
           item.preferredForwardBufferDuration != target {
            item.preferredForwardBufferDuration = target
        }
        if pendingSeek == nil, let position = finite(player.currentTime().seconds) {
            preparedMedia?.updatePlaybackPosition(pendingResumePosition ?? position,
                playing: playbackRequested && !probing && !probeRestoring)
        }
        if item?.status == .failed && failure == nil {
            fail(MediaDiagnostics.reason(for: item?.error,
                fallback: hasPlayed ? .playbackInterrupted : .loadFailed))
            return
        }
        if let item, item.status == .readyToPlay, failure == nil {
            if let source = selectedSource, !source.isLive, preparedMedia == nil,
               LivePolicy.isLive(sourceDuration: nil, itemDurationIndefinite: item.duration.isIndefinite) {
                selectedSource = source.withLivePresentation()
            }
            // Streaming assets may expose no AVAsset tracks. Inspect the ready
            // player item's tracks and size before concluding that video/audio is absent.
            let types = item.tracks.compactMap { $0.assetTrack?.mediaType }
            let completeTrackInfo = !types.isEmpty && types.count == item.tracks.count
            hasVideo = hasVideo || types.contains(.video)
                || (item.presentationSize.width > 0 && item.presentationSize.height > 0)
            if types.contains(.audio) { hasAudio = true }
            // A streaming item's tracks may arrive after readiness or change.
            // Their temporary lack of audio is not evidence of a silent source.
            // AirPlay can own the presentation and expose neither local tracks
            // nor a local size. A ready routed item must be allowed to start;
            // failed supplemental inspection is unknown, not proof of no video.
            // Still reject an item whose complete tracks show audio only.
            if hasVideo || (external && !completeTrackInfo) {
                loading = false
                timeoutTask?.cancel()
                if let url = pendingHistoryURL {
                    pendingHistoryURL = nil
                    recordHistory(url, title: title, kind: .video)
                }
            } else if completeTrackInfo {
                // Set the failure here without recursively entering refresh().
                fail(.noVideo)
                return
            }
            // Without a route, incomplete track information keeps loading until
            // video evidence arrives or the bounded load timeout expires.
        }
        if let target = pendingResumePosition, let item, item.status == .readyToPlay, !loading,
           !probeRestoring, !probeRestoreFailed, !probing {
            pendingInitialSeek = false
            pendingAutoplaySeek = false
            let duration = preparedMedia?.sourceDuration ?? finite(item.duration.seconds)
            let position = min(target, duration.map { max(0, $0 - 0.1) } ?? target)
            // Sequential EVENT output must publish the target before it can be sought.
            if preparedMedia?.usesBoundedCache != false
                || preparedMedia?.readyRanges?.contains(where: { $0.contains(position) }) == true {
                probePosition = position
                pendingResumePosition = position
                restoreProbePosition()
            }
        }
        // A growing EVENT playlist can open at its live edge; return a prepared
        // item to the beginning before any negotiation or playback.
        if pendingInitialSeek, let item, item.status == .readyToPlay, !loading {
            pendingInitialSeek = false
            if pendingResumePosition == nil, !pendingAutoplaySeek, (finite(player.currentTime().seconds) ?? 0) > 0.5 { player.seek(to: .zero) }
        }
        beginProbeIfReady()
        // A replacement on an already active route still needs a confirmed
        // finite starting position before an explicit send-and-play can run.
        if playWhenReady, pendingAutoplaySeek, !loading, item?.status == .readyToPlay,
           !probing, !probeRestoring, !probeRestoreFailed {
            pendingAutoplaySeek = false
            if selectedSource?.isLive != true,
               preparedMedia?.sourceDuration != nil || finite(item?.duration.seconds ?? .nan) != nil {
                probePosition = 0
                restoreProbePosition()
            }
        }
        if hasRetiredDelivery, !loading, item?.status == .readyToPlay, !probing && !probeRestoring && !probeWhenReady {
            releaseRetiredDelivery()
        }
        if playWhenReady, pendingResumePosition == nil, !loading, item?.status == .readyToPlay, !probeRestoring && !probeRestoreFailed {
            if external && !probing {
                playbackRequested = true
                probeWhenReady = false
                hasPlayed = true
                if replacingReceiverItem || changingSource || selectedIPTVChannelID != nil || replacementPlayTask != nil {
                    beginReplacementPlayback()
                } else {
                    playWhenReady = false
                    player.isMuted = false
                    player.play()
                }
            } else if !probing {
                notice = "Video is ready. Waiting for the receiver…"
            }
        }
        if external && !probing && !probeRestoring && !probeRestoreFailed && player.rate > 0 {
            hasPlayed = true
            player.isMuted = false
            if notice != upscalerNote { notice = nil }
        }
        // Observe the clock before publishing its new position. Receiver seeks
        // may trigger a KVO refresh before the time-jump notification arrives.
        if snapshot.isLive, liveFollowRequested, pendingSeek == nil, pendingResumePosition == nil,
           !loadInProgress, !probing, !probeRestoring, failure == nil,
           let previous = snapshot.position, let current = finite(player.currentTime().seconds),
           current < previous - 1 {
            liveFollowRequested = false
        }
        configureLivePlayback()
        // Inspect the original presentation only: an enhanced item's 2160p
        // output must not become the source resolution for future choices.
        if preparedMedia == nil, videoEnhancement == .original,
           let source = selectedSource, let height = item.map({ Double($0.presentationSize.height) }),
           height.isFinite, height > 0 {
            inspectedSourceHeight = (source.url, height)
            if Self.candidatesHeight(for: source, in: sourceCandidates) == nil {
                selectedQuality = Self.qualityLabel(height: Int(min(height.rounded(), 100_000)), frameRate: nil)
            }
            if height > 1080 && !enhancementOutput4K { enhancementOutput4K = true }
        }
        var next = PlaybackSnapshot()
        next.seekInProgress = pendingSeek != nil ? true : nil
        next.title = title
        next.externalPlaybackActive = player.isExternalPlaybackActive
        next.localPlaybackActive = localDebugPlayback ? true : nil
        next.error = playbackErrorDismissed ? nil : failure
        next.errorReason = failureReason
        next.loadingPhase = httpLoginRequest != nil ? "authentication" : resolving ? "resolving" : (preparing ? "preparing" : nil)
        next.preparationInProgress = enhancementJob != nil || (preparedMedia?.sourceDuration != nil && preparedMedia?.isProducing == true && !loading) ? true : nil
        next.preparationSpeed = !loading && failure == nil ? preparedMedia?.preparationSpeed : nil
        next.playbackPath = failure == nil
            ? (actualPlaybackPath ?? (preparing ? selectedSource?.plannedPath : selectedSource?.playbackPath)) : nil
        next.quality = selectedQuality
        next.sources = sourceOptions
        let choices = audioChoices
        next.audioOptions = choices.count > 1 ? choices.map(\.snapshot) : nil
        if let group = nativeSubtitleGroup, let item = mediaItem {
            let prefix = "\(sourceOptionsGeneration.uuidString)-subtitle-"
            let selectable = NativeMediaOptions.selectable(in: group, for: item)
            var options: [SubtitleOptionSnapshot] = []
            if group.allowsEmptySelection {
                options.append(SubtitleOptionSnapshot(id: prefix + "off", label: "Off"))
            }
            options += group.options.enumerated().compactMap { index, option -> SubtitleOptionSnapshot? in
                guard selectable.contains(option) else { return nil }
                let name = (nativeSubtitleTitles[index] ?? option.displayName).trimmingCharacters(in: .whitespacesAndNewlines)
                let label = name.isEmpty || name.count > 80 || name.contains("://")
                    ? "Subtitle \(index + 1)" : name
                return SubtitleOptionSnapshot(id: prefix + String(index), label: label)
            }
            next.subtitleOptions = options
            if let selected = item.currentMediaSelection.selectedMediaOption(in: group) {
                if selectable.contains(selected), let index = group.options.firstIndex(of: selected) {
                    next.selectedSubtitleID = prefix + String(index)
                }
            } else if group.allowsEmptySelection {
                next.selectedSubtitleID = prefix + "off"
            }
        }
        if let selectedNativeAudioID,
           let index = selectedSource?.hlsAudioOptions.firstIndex(where: { $0.id == selectedNativeAudioID }) {
            next.selectedAudioID = "\(sourceOptionsGeneration.uuidString)-audio-native-\(index)"
        } else if let selectedSource,
                  let index = sourceCandidates.firstIndex(where: {
                      $0.source.url == selectedSource.url && $0.source.audio?.url == selectedSource.audio?.url
                  }), sourceCandidates[index].source.audio != nil {
            next.selectedAudioID = "\(sourceOptionsGeneration.uuidString)-audio-candidate-\(index)"
        } else if let group = nativeAudioGroup, let item = mediaItem,
                  let selected = item.currentMediaSelection.selectedMediaOption(in: group),
                  let index = group.options.firstIndex(of: selected) {
            let id = "\(sourceOptionsGeneration.uuidString)-audio-installed-\(index)"
            if choices.contains(where: { $0.snapshot.id == id }) { next.selectedAudioID = id }
        }
        if let sourceChoice, let index = sourceCandidates.firstIndex(where: { $0.id == sourceChoice }) {
            next.selectedSourceID = sourceOptionID(index)
        }
        next.allowVideoConversion = allowVideoConversion
        // The per-item enhancement is gated by the shared conversion preference.
        // Reported only while an item is loaded (or attempted) so an idle
        // controller does not claim an enhancement.
        next.videoEnhancement = (mediaItem == nil && !loading && failure == nil) ? nil : videoEnhancement
        next.videoUpscaler = next.videoEnhancement == nil ? nil : videoUpscaler
        next.hasAudio = hasAudio
        next.queue = queueSnapshot
        next.duration = preparedMedia?.sourceDuration ?? item.flatMap { finite($0.duration.seconds) }
            ?? (pendingResumePosition != nil ? loadPreferences?.resumeDuration : nil)
        next.preparedRanges = loading || failure != nil ? nil : preparedMedia?.readyRanges
        // Keep the requested position visible while a quality replacement loads.
        // A new video hides the retained old item's clock; probes keep it stable.
        next.position = pendingSeek ?? pendingResumePosition ?? ((item == nil || loading || resolving || preparing) ? nil
            : ((probing || probeRestoring) ? probePosition : finite(player.currentTime().seconds)))
        if let size = item?.presentationSize, size.width.isFinite, size.height.isFinite,
           (1...16384).contains(size.width), (1...16384).contains(size.height) {
            next.reportedVideoWidth = Int(size.width.rounded()); next.reportedVideoHeight = Int(size.height.rounded())
        }
        next.seekableRanges = seekRanges(item?.seekableTimeRanges ?? [])
        next.isLive = item?.status == .readyToPlay && (selectedSource?.isLive == true || LivePolicy.isLive(
            sourceDuration: preparedMedia?.sourceDuration,
            itemDurationIndefinite: item?.duration.isIndefinite == true))
        next.followsLive = next.isLive ? liveFollowRequested : nil
        if next.isLive, let position = next.position, let edge = next.seekableRanges.last?.end {
            next.liveOffset = max(0, edge - position)
            next.recommendedLiveOffset = item.flatMap { finite($0.recommendedTimeOffsetFromLive.seconds) }
        }
        next.liveEdgeUpdateInterval = LivePolicy.edgeUpdateInterval(previous: snapshot, current: next)
        if let item {
            next.diagnostics = playbackDiagnostics(for: item)
        } else if let lastFailureDiagnostics {
            next.diagnostics = lastFailureDiagnostics
        } else if let lastLivePipeline {
            var diagnostics = PlaybackDiagnostics()
            diagnostics.livePipeline = lastLivePipeline
            next.diagnostics = diagnostics
        }
        next.state = PlaybackPolicy.state(hasItem: item != nil || loading || failure != nil,
            failed: failure != nil, ready: item?.status == .readyToPlay && !loading,
            connecting: probing || probeRestoring, external: external, ended: ended,
            playing: player.timeControlStatus == .playing, waiting: player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
            hasPlayed: hasPlayed)
        if pendingResumePosition != nil, !probeRestoreFailed, failure == nil {
            next.state = playWhenReady && external ? .buffering : .loading
            if next.loadingPhase == nil { next.loadingPhase = "restoring" }
        }
        if replacementPlayTask != nil, playWhenReady, external, failure == nil,
           player.timeControlStatus != .playing { next.state = .buffering }
        if pendingSeek != nil, seekPlayWhenReady, external, failure == nil { next.state = .playing }
        if let preparation = preparationTrace?.snapshot {
            if next.diagnostics == nil { next.diagnostics = PlaybackDiagnostics() }
            next.diagnostics?.preparation = preparation
        }
        if snapshot != next {
            let previous = snapshot
            snapshot = next
            if Self.shouldRefreshNowPlaying(previous, next) { updateNowPlaying() }
        }
        warmNextIfNeeded()
        checkpointHistory()
        updateSleepActivity()
    }

    /// Codec descriptions and player logs stay valid for several seconds. Buffer
    /// and transport fields are still read on every tick.
    private func playbackDiagnostics(for item: AVPlayerItem) -> PlaybackDiagnostics {
        let now = ContinuousClock.now
        let reuse = diagnosticsCacheItem == ObjectIdentifier(item) && diagnosticsCacheStatus == item.status
            && diagnosticsCacheTime.map { now < $0.advanced(by: .seconds(5)) } == true
        var diagnostics = reuse ? (diagnosticsCache ?? PlaybackDiagnostics()) : PlaybackDiagnostics()
        diagnostics.audioCodecTypes = nativeAudioGroup.flatMap { group in
            item.currentMediaSelection.selectedMediaOption(in: group)?.mediaSubTypes.map { $0.uint32Value }
        }
        // Keep the last completed format sample while the next asynchronous
        // read is in flight, but never carry it across player items.
        if !reuse, diagnosticsCacheItem == ObjectIdentifier(item) {
            diagnostics.videoCodecTypes = diagnosticsCache?.videoCodecTypes
            diagnostics.videoWidth = diagnosticsCache?.videoWidth
            diagnostics.videoHeight = diagnosticsCache?.videoHeight
            diagnostics.errorStatusCodes = diagnosticsCache?.errorStatusCodes
            diagnostics.observedBitrate = diagnosticsCache?.observedBitrate
            diagnostics.indicatedBitrate = diagnosticsCache?.indicatedBitrate
            diagnostics.stalls = diagnosticsCache?.stalls
        }
        diagnostics.itemStatus = switch item.status {
        case .unknown: "unknown"
        case .readyToPlay: "ready"
        case .failed: "failed"
        @unknown default: "other"
        }
        diagnostics.playerStatus = switch player.status {
        case .unknown: "unknown"
        case .readyToPlay: "ready"
        case .failed: "failed"
        @unknown default: "other"
        }
        diagnostics.timeControlStatus = switch player.timeControlStatus {
        case .paused: "paused"
        case .waitingToPlayAtSpecifiedRate: "waiting"
        case .playing: "playing"
        @unknown default: "other"
        }
        diagnostics.videoConfirmed = hasVideo
        diagnostics.sampledVideo = sampledVideo
        diagnostics.sourceDiscovery = sourceCandidates.compactMap(\.discovery).first
        diagnostics.hlsVariantCount = hlsVariantCount
        diagnostics.hlsVariants = hlsVariants
        diagnostics.sampleInspectionStatus = sampleInspectionStatus
        diagnostics.livePipeline = lastLivePipeline
        diagnostics.waitingReason = waitingReason(player.reasonForWaitingToPlay)
        diagnostics.bufferedRanges = seekRanges(item.loadedTimeRanges)
        diagnostics.bufferEmpty = item.isPlaybackBufferEmpty
        diagnostics.bufferFull = item.isPlaybackBufferFull
        diagnostics.likelyToKeepUp = item.isPlaybackLikelyToKeepUp
        diagnostics.nativeMetrics = metricsObserver?.values
        diagnostics.itemErrorCode = (item.error as NSError?)?.code
        if !reuse {
            diagnosticsCache = diagnostics
            diagnosticsCacheItem = ObjectIdentifier(item)
            diagnosticsCacheStatus = item.status
            diagnosticsCacheTime = now
            refreshDiagnosticFormats(for: item)
        }
        return diagnostics
    }

    private func refreshDiagnosticFormats(for item: AVPlayerItem) {
        guard diagnosticsFormatTask == nil else { return }
        let tracks = item.tracks.compactMap(\.assetTrack).filter { $0.mediaType == .video }
        let id = generation
        diagnosticsFormatTask = Task { [weak self, weak item] in
            var formats: [CMFormatDescription] = []
            for track in tracks {
                guard !Task.isCancelled else { return }
                if let loaded = try? await track.load(.formatDescriptions) { formats += loaded }
            }
            guard let item else { return }
            let logs = await MediaDiagnostics.playerLogs(for: item)
            guard !Task.isCancelled, let self,
                  self.generation == id, self.mediaItem === item else { return }
            self.diagnosticsFormatTask = nil
            guard self.diagnosticsCacheItem == ObjectIdentifier(item) else { return }
            self.diagnosticsCache?.errorStatusCodes = logs.errorStatusCodes
            self.diagnosticsCache?.observedBitrate = logs.observedBitrate
            self.diagnosticsCache?.indicatedBitrate = logs.indicatedBitrate
            self.diagnosticsCache?.stalls = logs.stalls
            self.diagnosticsCache?.videoCodecTypes = formats.isEmpty ? nil : Array(Set(formats.map(CMFormatDescriptionGetMediaSubType))).sorted()
            self.diagnosticsCache?.videoWidth = formats.map { Int(CMVideoFormatDescriptionGetDimensions($0).width) }.max()
            self.diagnosticsCache?.videoHeight = formats.map { Int(CMVideoFormatDescriptionGetDimensions($0).height) }.max()
            self.refresh()
        }
    }

    /// The system advances elapsed time from the last rate. Rewriting Now Playing
    /// on every playhead tick fights that clock.
    private static func shouldRefreshNowPlaying(_ previous: PlaybackSnapshot, _ next: PlaybackSnapshot) -> Bool {
        var stable = previous
        stable.position = next.position
        stable.liveOffset = next.liveOffset
        stable.diagnostics = next.diagnostics
        stable.preparedRanges = next.preparedRanges
        stable.preparationSpeed = next.preparationSpeed
        stable.preparationInProgress = next.preparationInProgress
        return stable != next
    }

    private func waitingReason(_ reason: AVPlayer.WaitingReason?) -> PlaybackWaitingReason? {
        switch reason {
        case .toMinimizeStalls: .minimizingStalls
        case .evaluatingBufferingRate: .evaluatingBufferingRate
        case .noItemToPlay: .noItem
        case .some: .other
        case nil: nil
        }
    }

    func displayError(_ error: Error) {
        notice = (error as? AppFailure)?.message ?? "The action could not be completed. Please try again."
    }

    /// Runs a user action and shows its failure as a notice.
    func perform(_ action: () throws -> Void) {
        do { try action() } catch { displayError(error) }
    }

    func togglePlayback() throws {
        if PlaybackPolicy.isPlaying(snapshot) { pause() } else { try play() }
    }

    func clearNotice() { notice = nil }

    /// Removes the visible failure text. Playback stays failed until the next load.
    func dismissPlaybackError() {
        guard failure != nil, !playbackErrorDismissed else { return }
        playbackErrorDismissed = true
        refresh()
    }

    /// Quit waits for cancelled jobs to reap their helpers and release temporary files.
    /// The wait is bounded so a stuck helper cannot keep the process open.
    func shutdownAndWait() async {
        shutdown()
        let pending = Array(drainingLoads.values)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ShutdownResume(continuation)
            Task {
                for job in pending { await job.value }
                await playbackLog.flush()
                once.finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                once.finish()
            }
        }
    }

    func shutdown() {
        playbackLogTask?.cancel(); playbackLogTask = nil
        playbackLog.setEnabled(false)
        debugWindowObservation = nil
        (debugWindow?.contentView as? AVPlayerView)?.player = nil
        debugWindow?.close(); debugWindow = nil
        cancelIPTVImport()
        stop()
        detachPlayer()
        remoteTargets.forEach { $0.0.removeTarget($0.1) }
        remoteTargets.removeAll()
    }

    private func installRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let repeatTarget = center.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let mode = (event as? MPChangeRepeatModeCommandEvent)?.repeatType else { return .commandFailed }
            return Self.onMain { self?.setRepeat(mode) ?? .commandFailed }
        }
        remoteTargets.append((center.changeRepeatModeCommand, repeatTarget))
        let shuffleTarget = center.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let mode = (event as? MPChangeShuffleModeCommandEvent)?.shuffleType else { return .commandFailed }
            return Self.onMain { self?.setShuffle(mode) ?? .commandFailed }
        }
        remoteTargets.append((center.changeShuffleModeCommand, shuffleTarget))
        let rateCommand = center.changePlaybackRateCommand
        let rateTarget = rateCommand.addTarget { [weak self] event in
            guard let rate = (event as? MPChangePlaybackRateCommandEvent)?.playbackRate else { return .commandFailed }
            return Self.onMain { self?.setRemoteRate(rate) ?? .commandFailed }
        }
        remoteTargets.append((rateCommand, rateTarget))
        register(center.playCommand, command: .play)
        register(center.pauseCommand, command: .pause)
        register(center.stopCommand, command: .stop)
        register(center.previousTrackCommand, command: .previous)
        register(center.nextTrackCommand, command: .next)
        for (command, forward) in [(center.seekForwardCommand, true), (center.seekBackwardCommand, false)] {
            let target = command.addTarget { [weak self] event in
                guard let type = (event as? MPSeekCommandEvent)?.type else { return .commandFailed }
                return Self.onMain { self?.remoteSeek(type, forward: forward) ?? .commandFailed }
            }
            remoteTargets.append((command, target))
        }
        for (command, forward) in [(center.skipForwardCommand, true), (center.skipBackwardCommand, false)] {
            command.preferredIntervals = [10]
            let target = command.addTarget { [weak self] event in
                guard let event = event as? MPSkipIntervalCommandEvent else { return .commandFailed }
                let interval = event.interval
                return Self.onMain { self?.performRemoteSkip(interval: interval, forward: forward) ?? .commandFailed }
            }
            remoteTargets.append((command, target))
        }
        for (command, enabled) in [(center.enableLanguageOptionCommand, true), (center.disableLanguageOptionCommand, false)] {
            let target = command.addTarget { [weak self] event in
                guard let event = event as? MPChangeLanguageOptionCommandEvent else { return .commandFailed }
                let option = event.languageOption
                return Self.onMain { self?.selectRemoteLanguage(option, enabled: enabled) ?? .commandFailed }
            }
            remoteTargets.append((command, target))
        }
        let target = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Self.onMain {
                guard let self else { return .commandFailed }
                do {
                    if PlaybackPolicy.isPlaying(self.snapshot) { self.pause() } else { try self.play() }
                    return .success
                } catch { return .commandFailed }
            }
        }
        remoteTargets.append((center.togglePlayPauseCommand, target))
        let seekTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            return Self.onMain {
                guard let self else { return .commandFailed }
                do { try self.seek(seconds); return .success } catch { return .commandFailed }
            }
        }
        remoteTargets.append((center.changePlaybackPositionCommand, seekTarget))
    }

    private var supportedRates: [Float] {
        guard playbackOutputAvailable, !snapshot.isLive, snapshot.duration != nil, preparedMedia == nil,
              !loadInProgress, !probing, !probeRestoring, failure == nil,
              let item = mediaItem, item.status == .readyToPlay else { return [] }
        return item.canPlaySlowForward ? [0.5, 1, 1.5, 2] : [1, 1.5, 2]
    }

    func setRemoteRate(_ rate: Float) -> MPRemoteCommandHandlerStatus {
        guard pendingSeek == nil, supportedRates.contains(rate) else { return .commandFailed }
        player.defaultRate = rate
        if player.rate != 0 { player.rate = rate }
        updateNowPlaying()
        return .success
    }

    private var heldSeek: Task<Void, Never>?

    func remoteSeek(_ type: MPSeekCommandEventType, forward: Bool) -> MPRemoteCommandHandlerStatus {
        heldSeek?.cancel()
        guard type == .beginSeeking else { return .success }
        guard performRemoteSkip(interval: 5, forward: forward) == .success else { return .commandFailed }
        heldSeek = Task { [weak self] in
            // Bound the gesture if a receiver drops the end event.
            for _ in 0..<29 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !Task.isCancelled, self.playbackOutputAvailable, !self.ended else { return }
                if self.pendingSeek == nil, self.performRemoteSkip(interval: 5, forward: forward) != .success { return }
            }
        }
        return .success
    }

    func performRemoteSkip(interval: Double, forward: Bool) -> MPRemoteCommandHandlerStatus {
        guard interval.isFinite, interval > 0 else { return .commandFailed }
        do { try skip(by: forward ? interval : -interval); return .success }
        catch { return .commandFailed }
    }

    func selectRemoteLanguage(_ option: MPNowPlayingInfoLanguageOption, enabled: Bool) -> MPRemoteCommandHandlerStatus {
        guard !loadInProgress, failure == nil, !probing, !probeRestoring,
              let item = mediaItem, item.status == .readyToPlay,
              let entry = nowPlayingLanguages.entry(for: option),
              enabled || entry.group.allowsEmptySelection else { return .commandFailed }
        if enabled, !NativeMediaOptions.selectable(in: entry.group, for: item).contains(entry.native) {
            return .commandFailed
        }
        // A delayed disable for an option that is no longer selected must not
        // turn off a newer selection in the same group.
        if !enabled, item.currentMediaSelection.selectedMediaOption(in: entry.group) != entry.native {
            return .commandFailed
        }
        if entry.option.languageOptionType == .audible { player.appliesMediaSelectionCriteriaAutomatically = false }
        item.select(enabled ? entry.native : nil, in: entry.group)
        synchronizeNativeMediaSelection(in: item)
        refresh()
        return .success
    }

    private func synchronizeNativeMediaSelection(in item: AVPlayerItem) {
        if let group = nativeAudioGroup {
            if let selected = item.currentMediaSelection.selectedMediaOption(in: group) {
                selectedNativeAudioID = selectedSource?.hlsAudioOptions.first {
                    Self.matchAudio($0, in: group) == selected
                }?.id
            } else { selectedNativeAudioID = nil }
        }
        if let group = nativeSubtitleGroup {
            if let option = item.currentMediaSelection.selectedMediaOption(in: group) {
                let title = group.options.firstIndex(of: option).flatMap { nativeSubtitleTitles[$0] }
                subtitlePreference = .track(language: option.locale?.identifier, name: title ?? option.displayName)
            } else if group.allowsEmptySelection { subtitlePreference = .off }
        }
    }

    private func register(_ remote: MPRemoteCommand, command: Command) {
        let target = remote.addTarget { [weak self] _ in
            Self.onMain {
                guard let self else { return .commandFailed }
                do {
                    switch command {
                    case .play: try self.play()
                    case .pause: self.pause()
                    case .stop: self.stop()
                    case .previous: try self.previous()
                    case .next: try self.next()
                    default: return .commandFailed
                    }
                    return .success
                } catch { return .commandFailed }
            }
        }
        remoteTargets.append((remote, target))
    }

    nonisolated private static func onMain(_ action: @MainActor @Sendable () -> MPRemoteCommandHandlerStatus) -> MPRemoteCommandHandlerStatus {
        if Thread.isMainThread { return MainActor.assumeIsolated { action() } }
        return DispatchQueue.main.sync { action() }
    }

    var nowPlayingRate: Float {
        snapshot.state == .playing && player.timeControlStatus == .playing && !probing && !probeRestoring
            && pendingSeek == nil ? player.rate : 0
    }

    private func updateNowPlaying() {
        guard integratesWithSystemPlayback else { return }
        let center = MPRemoteCommandCenter.shared()
        let hasItem = mediaItem != nil && failure == nil
        center.playCommand.isEnabled = hasItem && !loading && snapshot.playbackOutputActive && !probing && !probeRestoring
        let rates = supportedRates
        center.changePlaybackRateCommand.isEnabled = !rates.isEmpty
        if !rates.isEmpty { center.changePlaybackRateCommand.supportedPlaybackRates = rates.map { NSNumber(value: $0) } }
        center.pauseCommand.isEnabled = hasItem
        center.stopCommand.isEnabled = hasItem || loading || waitingScreen.isActive
        center.togglePlayPauseCommand.isEnabled = center.playCommand.isEnabled
        center.changePlaybackPositionCommand.isEnabled = center.playCommand.isEnabled && !snapshot.seekableRanges.isEmpty
        center.skipForwardCommand.isEnabled = center.playCommand.isEnabled && PlaybackPolicy.canSeek(snapshot)
        center.skipBackwardCommand.isEnabled = center.skipForwardCommand.isEnabled
        center.seekForwardCommand.isEnabled = center.skipForwardCommand.isEnabled
        center.seekBackwardCommand.isEnabled = center.skipForwardCommand.isEnabled
        let canSelectLanguage = hasItem && !loadInProgress && !probing && !probeRestoring
            && mediaItem?.status == .readyToPlay
        center.enableLanguageOptionCommand.isEnabled = canSelectLanguage && mediaItem.map {
            !nowPlayingLanguages.selectableEntries(in: $0).isEmpty
        } == true
        center.disableLanguageOptionCommand.isEnabled = canSelectLanguage && nowPlayingLanguages.entries.contains { $0.group.allowsEmptySelection }
        center.changeRepeatModeCommand.isEnabled = queue != nil
        center.changeRepeatModeCommand.currentRepeatType = repeatMode
        center.changeShuffleModeCommand.isEnabled = (queue?.entries.count ?? 0) > 1
        center.changeShuffleModeCommand.currentShuffleType = shuffleEnabled ? .items : .off
        center.previousTrackCommand.isEnabled = queue?.hasPrevious == true
        center.nextTrackCommand.isEnabled = queue?.hasNext == true
        let info = MPNowPlayingInfoCenter.default()
        if hasItem {
            var metadata: [String: Any] = [MPMediaItemPropertyTitle: title,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
                MPNowPlayingInfoPropertyPlaybackRate: nowPlayingRate,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: player.defaultRate,
                MPNowPlayingInfoPropertyIsLiveStream: snapshot.isLive]
            if let position = snapshot.position { metadata[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position }
            if let duration = snapshot.duration { metadata[MPMediaItemPropertyPlaybackDuration] = duration }
            if let artwork = nowPlayingArtwork.artwork { metadata[MPMediaItemPropertyArtwork] = artwork }
            if let item = mediaItem {
                metadata[MPNowPlayingInfoPropertyAvailableLanguageOptions] = nowPlayingLanguages.groups(in: item)
                metadata[MPNowPlayingInfoPropertyCurrentLanguageOptions] = nowPlayingLanguages.current(in: item)
            }
            if let queue {
                metadata[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queue.currentIndex
                metadata[MPNowPlayingInfoPropertyPlaybackQueueCount] = queue.entries.count
            }
            info.nowPlayingInfo = metadata
            info.playbackState = snapshot.state == .playing ? .playing : .paused
        } else if waitingScreen.isActive {
            info.nowPlayingInfo = [MPMediaItemPropertyTitle: "AirThrow — Ready to play",
                                  MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue]
            info.playbackState = .playing
        } else { info.nowPlayingInfo = nil; info.playbackState = .stopped }
    }

    private func updateSleepActivity() {
        // Loading and route negotiation may need the Mac even before playback.
        // Once Play is requested, transient AVPlayer pauses must not permit idle
        // sleep; prepared and local media also depend on this Mac's HTTP server.
        let needsActivity = loading || resolving || preparing || probing || probeRestoring
            || pendingSeek != nil || playbackRequested || waitingScreen.isActive
        if needsActivity && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Preparing or playing AirPlay video")
        } else if !needsActivity, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}

@MainActor
protocol PlaybackMetricsObserving: AnyObject {
    var values: NativePlaybackMetrics? { get }
    func cancel()
}

/// Consume native events without inspecting request resources, identifiers or
/// error objects. One observer belongs to one installed player item.
@available(macOS 15, *)
@MainActor
final class NativePlaybackMetricsObserver: PlaybackMetricsObserving {
    private(set) var values: NativePlaybackMetrics?
    private var task: Task<Void, Never>?
    private var modeTask: Task<Void, Never>?
    private var requestID = UUID()
    private var seekStarted: Date?

    func start(item: AVPlayerItem, changed: @escaping @MainActor () -> Void) {
        cancel()
        values = nil
        seekStarted = nil
        let id = requestID
        // Subscribe to playback events directly, without resource requests.
        let initial = item.metrics(forType: AVMetricPlayerItemInitialLikelyToKeepUpEvent.self)
        let seek = item.metrics(forType: AVMetricPlayerItemSeekEvent.self)
        let completed = item.metrics(forType: AVMetricPlayerItemSeekDidCompleteEvent.self)
        let stalls = item.metrics(forType: AVMetricPlayerItemStallEvent.self)
        let variants = item.metrics(forType: AVMetricPlayerItemVariantSwitchEvent.self)
        let summary = item.metrics(forType: AVMetricPlayerItemPlaybackSummaryEvent.self)
        let events = initial.chronologicalMerge(with: seek, completed, stalls, variants, summary)
        let publish: @MainActor (AVMetricEvent) -> Void = { [weak self] event in
            guard !Task.isCancelled, let self, self.requestID == id else { return }
            if self.consume(event) { changed() }
        }
        task = Task {
            do {
                for try await (event, _) in events { publish(event) }
            } catch { /* Metrics are optional and must never fail playback. */ }
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            let modes = item.metrics(forType: AVMetricPlaybackModeSwitchEvent.self)
            modeTask = Task {
                do { for try await event in modes { publish(event) } }
                catch { /* Optional diagnostic stream. */ }
            }
        }
        #endif
    }

    func cancel() {
        requestID = UUID()
        task?.cancel(); task = nil
        modeTask?.cancel(); modeTask = nil
        seekStarted = nil
    }

    private func consume(_ event: AVMetricEvent) -> Bool {
        var next = values ?? NativePlaybackMetrics()
        switch event {
        case let initial as AVMetricPlayerItemInitialLikelyToKeepUpEvent:
            next.startupSeconds = Self.nonnegative(initial.timeTaken)
        case is AVMetricPlayerItemSeekEvent:
            seekStarted = event.date
        case let completed as AVMetricPlayerItemSeekDidCompleteEvent:
            next.completedSeeks = min(1_000_000, (next.completedSeeks ?? 0) + 1)
            next.lastSeekWasBuffered = completed.didSeekInBuffer
            if let seekStarted { next.lastSeekSeconds = Self.nonnegative(event.date.timeIntervalSince(seekStarted)) }
            seekStarted = nil
        case is AVMetricPlayerItemStallEvent:
            next.stallCount = min(1_000_000, (next.stallCount ?? 0) + 1)
        case is AVMetricPlayerItemVariantSwitchEvent:
            next.variantSwitchCount = min(1_000_000, (next.variantSwitchCount ?? 0) + 1)
        case let summary as AVMetricPlayerItemPlaybackSummaryEvent:
            next.startupSeconds = Self.nonnegative(summary.timeSpentInInitialStartup) ?? next.startupSeconds
            next.stallCount = max(next.stallCount ?? 0, summary.stallCount)
            next.variantSwitchCount = max(next.variantSwitchCount ?? 0, summary.variantSwitchCount)
            next.stallRecoverySeconds = Self.nonnegative(summary.timeSpentRecoveringFromStall)
            next.averageBitrate = Self.nonnegative(Double(summary.timeWeightedAverageBitrate))
        default:
            #if compiler(>=6.4)
            if #available(macOS 27, *), let change = event as? AVMetricPlaybackModeSwitchEvent {
                switch change.mode {
                case .local: next.mode = .local
                case .airPlayVideo: next.mode = .airPlayVideo
                @unknown default: break
                }
            }
            #else
            break
            #endif
        }
        guard next != (values ?? NativePlaybackMetrics()) else { return false }
        values = next
        return true
    }

    private static func nonnegative(_ value: Double) -> Double? {
        value.isFinite && value >= 0 ? value : nil
    }
}

@MainActor
enum NativeMediaOptions {
    static func selectable(in group: AVMediaSelectionGroup, for item: AVPlayerItem) -> [AVMediaSelectionOption] {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return item.selectableMediaSelectionOptions(in: group) }
        #endif
        return group.options
    }
}

/// Session-scoped identifiers prevent commands for a retired item from selecting
/// an unrelated track in its replacement. Only native media groups are exposed.
@MainActor
struct NowPlayingLanguages {
    struct Entry {
        let option: MPNowPlayingInfoLanguageOption
        let native: AVMediaSelectionOption
        let group: AVMediaSelectionGroup
    }
    private(set) var entries: [Entry] = []

    init(audio: AVMediaSelectionGroup? = nil, subtitles: AVMediaSelectionGroup? = nil, generation: UUID = UUID()) {
        for (type, group) in [(MPNowPlayingInfoLanguageOptionType.audible, audio), (.legible, subtitles)] {
            guard let group else { continue }
            let choices = group.options.enumerated().compactMap { index, native -> Entry? in
                guard let supplied = native.makeNowPlayingInfoLanguageOption() else { return nil }
                let label = native.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                let safeLabel = label.isEmpty || label.count > 80 || label.contains("://")
                    ? (type == .audible ? "Audio" : "Subtitles") + " \(index + 1)" : label
                let option = MPNowPlayingInfoLanguageOption(type: type,
                    languageTag: supplied.languageTag ?? "und", characteristics: supplied.languageOptionCharacteristics,
                    displayName: safeLabel, identifier: "\(generation.uuidString)-\(type.rawValue)-\(index)")
                return Entry(option: option, native: native, group: group)
            }
            guard !choices.isEmpty else { continue }
            entries += choices
        }
    }

    func selectableEntries(in item: AVPlayerItem) -> [Entry] {
        var available: [ObjectIdentifier: [AVMediaSelectionOption]] = [:]
        return entries.filter { entry in
            let id = ObjectIdentifier(entry.group)
            if available[id] == nil { available[id] = NativeMediaOptions.selectable(in: entry.group, for: item) }
            return available[id]?.contains(entry.native) == true
        }
    }

    func groups(in item: AVPlayerItem) -> [MPNowPlayingInfoLanguageOptionGroup] {
        let available = selectableEntries(in: item)
        var seen = Set<ObjectIdentifier>()
        return available.compactMap { entry in
            guard seen.insert(ObjectIdentifier(entry.group)).inserted else { return nil }
            let choices = available.filter { $0.group === entry.group }
            return MPNowPlayingInfoLanguageOptionGroup(languageOptions: choices.map(\.option),
                defaultLanguageOption: choices.first { $0.native == entry.group.defaultOption }?.option,
                allowEmptySelection: entry.group.allowsEmptySelection)
        }
    }

    func entry(for option: MPNowPlayingInfoLanguageOption) -> Entry? {
        guard let identifier = option.identifier else { return nil }
        return entries.first { $0.option.identifier == identifier && $0.option.languageOptionType == option.languageOptionType }
    }

    func current(in item: AVPlayerItem) -> [MPNowPlayingInfoLanguageOption] {
        selectableEntries(in: item).filter { item.currentMediaSelection.selectedMediaOption(in: $0.group) == $0.native }.map(\.option)
    }
}

/// One optional poster per finite item. Its independent asset and decoder can
/// be cancelled without cancelling AVPlayer's asset or changing its position.
@MainActor
final class NowPlayingArtworkLoader {
    private(set) var artwork: MPMediaItemArtwork?
    private var task: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var asset: AVURLAsset?
    private var generator: AVAssetImageGenerator?
    private var requestID = UUID()
    private let timeout: Duration

    init(timeout: Duration = .seconds(5)) { self.timeout = timeout }

    func cancel() {
        requestID = UUID()
        deadline?.cancel(); deadline = nil
        task?.cancel(); task = nil
        generator?.cancelAllCGImageGeneration(); generator = nil
        asset?.cancelLoading(); asset = nil
        artwork = nil
    }

    func load(url: URL, allowVideoFrame: Bool, changed: @escaping @MainActor () -> Void) {
        cancel()
        let id = requestID
        let asset = AVURLAsset(url: url)
        self.asset = asset
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.requestID == id {
                    self.deadline?.cancel(); self.deadline = nil
                    self.task = nil; self.asset = nil; self.generator = nil
                }
            }
            do {
                let duration = try await asset.load(.duration).seconds
                guard duration.isFinite, duration > 0 else { return }
                var image: CGImage?
                let metadata = (try? await asset.load(.commonMetadata)) ?? []
                for item in metadata.prefix(64) where item.commonKey == .commonKeyArtwork {
                    try Task.checkCancellation()
                    guard let data = try? await item.load(.dataValue), data.count <= 4 * 1024 * 1024 else { continue }
                    image = await Task.detached(priority: .utility) { Self.decode(data) }.value
                    if image != nil { break }
                }
                try Task.checkCancellation()
                if image == nil, allowVideoFrame {
                    let generator = AVAssetImageGenerator(asset: asset)
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 640, height: 640)
                    generator.requestedTimeToleranceBefore = .positiveInfinity
                    generator.requestedTimeToleranceAfter = .positiveInfinity
                    self.generator = generator
                    let time = CMTime(seconds: min(1, duration / 10), preferredTimescale: 600)
                    image = await withCheckedContinuation { continuation in
                        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, _ in
                            continuation.resume(returning: result == .succeeded ? image : nil)
                        }
                    }
                }
                guard !Task.isCancelled, self.requestID == id, let image else { return }
                let size = NSSize(width: image.width, height: image.height)
                // MediaPlayer requests artwork on its own queue. Capture the
                // immutable bitmap without inheriting this task's MainActor.
                self.artwork = MPMediaItemArtwork(boundsSize: size) { @Sendable _ in
                    NSImage(cgImage: image, size: size)
                }
                changed()
            } catch { /* Optional metadata must never fail playback or expose source errors. */ }
        }
        deadline = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.requestID == id else { return }
            self.cancel()
        }
    }

    nonisolated private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640
        ] as CFDictionary)
    }
}

/// Bridges the Settings cookie choice to the resolver. An `AIRTHROW_*`
/// environment override wins over the saved preference so power users and the
/// CLI can force a source without touching the UI.
enum YouTubeCookiePreference {
    static let modeKey = "youtubeCookiesMode"
    static let browserKey = "youtubeCookiesBrowser"
    static let filePathKey = "youtubeCookiesFilePath"
    static let defaultBrowser = "safari"
    static var browsers: [String] { YouTubeCookies.supportedBrowsers }

    static func installedBrowsers(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        YouTubeCookies.installedBrowsers(home: home)
    }

    static func current(environment: [String: String] = ProcessInfo.processInfo.environment,
                        defaults: UserDefaults = .standard) -> YouTubeCookies {
        let override = YouTubeCookies.fromEnvironment(environment)
        if override != .none { return override }
        return fromDefaults(defaults)
    }

    static func fromDefaults(_ defaults: UserDefaults = .standard) -> YouTubeCookies {
        switch defaults.string(forKey: modeKey) {
        case "browser":
            let browser = (defaults.string(forKey: browserKey) ?? defaultBrowser).lowercased()
            guard browsers.contains(browser) else { return .none }
            return .browser(browser)
        case "file":
            guard let path = defaults.string(forKey: filePathKey), path.hasPrefix("/") else { return .none }
            return .file(URL(fileURLWithPath: path))
        default:
            return .none
        }
    }
}


/// One cookie source with a browser-only service filter. File sources are
/// automatically scoped to the loaded website; cookie contents stay out of defaults.
enum WebsiteCookiePreference {
    static let modeKey = "websiteCookiesMode"
    static let browserKey = "websiteCookiesBrowser"
    static let filePathKey = "websiteCookiesFilePath"
    static let servicesKey = "websiteCookiesServices"
    static let defaultBrowser = YouTubeCookiePreference.defaultBrowser
    static let allServices = WebsiteService.allCases.map(\.rawValue).joined(separator: ",")

    // Keys from the earlier per-service settings, used only for migration.
    static func key(_ service: WebsiteService, _ field: String) -> String {
        if service == .youtube {
            switch field {
            case "mode": return YouTubeCookiePreference.modeKey
            case "browser": return YouTubeCookiePreference.browserKey
            case "filePath": return YouTubeCookiePreference.filePathKey
            default: break
            }
        }
        return "websiteSession.\(service.rawValue).\(field)"
    }

    static func prepare(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: modeKey) == nil else { return }
        let enabled = WebsiteService.allCases.filter { service in
            if defaults.object(forKey: key(service, "enabled")) != nil {
                return defaults.bool(forKey: key(service, "enabled"))
            }
            return service == .youtube && YouTubeCookiePreference.fromDefaults(defaults) != .none
        }
        // Prefer the existing YouTube choice, otherwise the first enabled site.
        if let service = enabled.first {
            defaults.set(defaults.string(forKey: key(service, "mode")) ?? "browser", forKey: modeKey)
            defaults.set(defaults.string(forKey: key(service, "browser")) ?? defaultBrowser, forKey: browserKey)
            defaults.set(defaults.string(forKey: key(service, "filePath")) ?? "", forKey: filePathKey)
            defaults.set(enabled.map(\.rawValue).joined(separator: ","), forKey: servicesKey)
        } else if defaults.object(forKey: servicesKey) == nil {
            defaults.set(allServices, forKey: servicesKey)
        }
    }

    static func selectedServices(_ value: String) -> Set<WebsiteService> {
        Set(value.split(separator: ",").compactMap { WebsiteService(rawValue: String($0)) })
    }

    static func configuredSource(defaults: UserDefaults = .standard) -> YouTubeCookies {
        prepare(defaults)
        switch defaults.string(forKey: modeKey) {
        case "browser":
            let browser = (defaults.string(forKey: browserKey) ?? defaultBrowser).lowercased()
            return YouTubeCookies.supportedBrowsers.contains(browser) ? .browser(browser) : .none
        case "file":
            guard let path = defaults.string(forKey: filePathKey), path.hasPrefix("/") else { return .none }
            return .file(URL(fileURLWithPath: path))
        default: return .none
        }
    }

    static func source(_ service: WebsiteService, defaults: UserDefaults = .standard) -> YouTubeCookies {
        let source = configuredSource(defaults: defaults)
        if case .browser = source {
            guard selectedServices(defaults.string(forKey: servicesKey) ?? allServices).contains(service) else { return .none }
        }
        return source
    }

    static func current(environment: [String: String] = ProcessInfo.processInfo.environment,
                        defaults: UserDefaults = .standard) -> WebsiteSessions {
        var sources: [WebsiteService: YouTubeCookies] = [:]
        for service in WebsiteService.allCases { sources[service] = source(service, defaults: defaults) }
        let override = YouTubeCookies.fromEnvironment(environment)
        let mode = defaults.string(forKey: modeKey)
        let legacyDisabled = defaults.object(forKey: key(.youtube, "enabled")) != nil
            && !defaults.bool(forKey: key(.youtube, "enabled"))
        let allowsOverride = mode == "file" || (mode == "browser" && source(.youtube, defaults: defaults) != .none)
            || (mode == nil && !legacyDisabled)
        if override != .none, allowsOverride { sources[.youtube] = override }
        return WebsiteSessions(sources: sources)
    }
}

private extension MediaCandidate {
    /// The same video stream, possibly paired with a different audio track.
    func sharesVideo(with other: MediaCandidate) -> Bool {
        source.url == other.source.url && source.headers == other.source.headers
            && source.playbackPath == other.source.playbackPath
    }
    var audioLanguage: String? { audioDescription?.components(separatedBy: " · ").first }
}
