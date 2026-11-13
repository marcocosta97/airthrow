import AppKit
import Combine
import SwiftUI
#if SWIFT_PACKAGE
import AirThrowCore
#endif

/// Cookie-source check state for the Settings page. Held by the app delegate
/// so the view can observe it without a `@State` macro (unavailable to the
/// Command Line Tools SwiftUI build).
@MainActor
final class CookieStatusModel: ObservableObject {
    enum Check: Equatable {
        case idle
        case checking
        case result(YouTubeCookieStatus)
    }

    @Published private(set) var checks: [WebsiteService: Check] = [:]
    enum FileCheck: Equatable {
        case idle
        case checking
        case result(CookieFileInspection)
    }
    @Published private(set) var fileCheck: FileCheck = .idle
    private var fileTask: Task<Void, Never>?
    private var fileRevision = 0
    private let inspectFile: @Sendable (URL) -> CookieFileInspection
    @Published private(set) var installedBrowsers: [String] = []
    private var task: Task<Void, Never>?
    private var requested: [WebsiteService: YouTubeCookies] = [:]
    private var revisions: [WebsiteService: Int] = [:]
    private var pending = Set<WebsiteService>()
    private let probe: @Sendable (WebsiteService, YouTubeCookies, URL) -> YouTubeCookieStatus

    init(probe: @escaping @Sendable (WebsiteService, YouTubeCookies, URL) -> YouTubeCookieStatus = { service, source, home in
             source.probe(for: service, home: home)
         },
         inspectFile: @escaping @Sendable (URL) -> CookieFileInspection = CookieFileInspection.inspect) {
        self.probe = probe
        self.inspectFile = inspectFile
    }

    func refreshSelection(source: YouTubeCookies, services: Set<WebsiteService>) {
        fileRevision += 1
        fileTask?.cancel()
        fileTask = nil
        fileCheck = .idle
        for service in WebsiteService.allCases {
            refresh(for: services.contains(service) && isBrowser(source) ? source : .none, service: service)
        }
        guard case .file(let url) = source else { return }
        fileCheck = .checking
        let revision = fileRevision
        let inspect = inspectFile
        fileTask = Task { [weak self] in
            let result = await Task.detached { inspect(url) }.value
            guard let self, self.fileRevision == revision else { return }
            self.fileCheck = .result(result)
            self.fileTask = nil
        }
    }

    private func isBrowser(_ source: YouTubeCookies) -> Bool {
        if case .browser = source { return true }
        return false
    }

    func discoverBrowsers() {
        installedBrowsers = YouTubeCookiePreference.installedBrowsers()
    }

    func refresh(for source: YouTubeCookies, service: WebsiteService = .youtube) {
        requested[service] = source
        revisions[service, default: 0] += 1
        checks[service] = source == .none ? .idle : .checking
        if source == .none { pending.remove(service) }
        else { pending.insert(service) }
        // Serialize browser/Keychain reads and coalesce each service to its
        // latest choice. Disabling one cannot revive a stale check result.
        guard task == nil, !pending.isEmpty else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let probe = self.probe
        task = Task { [weak self] in
            while let self, let service = WebsiteService.allCases.first(where: { self.pending.contains($0) }) {
                self.pending.remove(service)
                let source = self.requested[service] ?? .none
                let revision = self.revisions[service]
                let result = await Task.detached { probe(service, source, home) }.value
                if self.revisions[service] == revision { self.checks[service] = .result(result) }
            }
            self?.task = nil
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case playback = "Playback"
    case mediaPreparation = "Media preparation"
    case upscaling = "Upscaling"
    case cleanup = "Cleanup"
    case storage = "Prepared video storage"
    case catalogs = "Xtream catalogs"
    case cookies = "Cookies"
    case debug = "Debug"

    var id: Self { self }
    var symbol: String {
        switch self {
        case .playback: "play.circle"
        case .mediaPreparation: "film"
        case .upscaling: "arrow.up.left.and.arrow.down.right"
        case .cleanup: "wand.and.stars"
        case .storage: "internaldrive"
        case .catalogs: "tv"
        case .cookies: "person.crop.circle"
        case .debug: "ladybug"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var controller: PlaybackController
    @ObservedObject var cookieStatus: CookieStatusModel
    var page: SettingsPage = .playback
    @AppStorage(TimelinePreviewStore.enabledPreferenceKey) private var showTimelineThumbnails = true
    @AppStorage("afterPlaybackBehavior") private var behavior = AfterPlaybackBehavior.keepConnected.rawValue
    @AppStorage(PreparationPreferences.audioModeKey) private var preparedAudioMode = PreparedAudioMode.compatible.rawValue
    @AppStorage(PreparationPreferences.maximumGiBKey) private var preparationGiB = 2
    @AppStorage(PreparationPreferences.retainAllKey) private var retainAll = false
    @AppStorage(PreparationPreferences.completeFileKey) private var completeFile = false
    @AppStorage(PreparationPreferences.windowSecondsKey) private var windowSeconds = 60
    var preferences: UserDefaults = .standard
    @State private var upscalerRanking = VideoUpscaler.defaultRanking
    @AppStorage(PreparationPreferences.aiBeforePlaybackKey) private var aiBeforePlayback = false
    @AppStorage(PreparationPreferences.noiseReductionKey) private var noiseReduction = CleanupNoiseReduction.defaultBackend.rawValue

    var body: some View {
        Form {
            if page == .playback {
                Section("Playback") {
                    Toggle("Autoplay videos", isOn: Binding(
                        get: { controller.autoplayVideos },
                        set: { controller.setAutoplayVideos($0) }))
                    .settingsDescription("Start loaded or selected videos as soon as the video and AirPlay receiver are ready.")
                    Toggle("Show timeline thumbnails on this Mac", isOn: $showTimelineThumbnails)
                        .settingsDescription("Show video frames while hovering or scrubbing. Turning this off stops thumbnail generation; timestamps remain available.")
                    Toggle("Show a waiting screen on the TV", isOn: Binding(
                        get: { controller.showReceiverWaitingScreen },
                        set: { controller.setShowReceiverWaitingScreen($0) }))
                    .settingsDescription("When choosing a receiver with no video loaded, show AirThrow on a black background. Stays on until you load a video, press Stop, or leave on the TV.")
                    Picker("After a video finishes", selection: $behavior) {
                        Text("Keep AirPlay connected").tag(AfterPlaybackBehavior.keepConnected.rawValue)
                        Text("Unload finished video").tag(AfterPlaybackBehavior.unloadVideo.rawValue)
                    }
                    .settingsDescription(behavior == AfterPlaybackBehavior.unloadVideo.rawValue
                         ? "Unload the video so Apple TV can return to its normal screen."
                         : "Keep the finished video loaded and the receiver available for replay.")
                }
            }
            if page == .mediaPreparation {
                Section("Media preparation") {
                    Picker("Prepared audio", selection: $preparedAudioMode) {
                        Text("Compatible").tag(PreparedAudioMode.compatible.rawValue)
                        Text("Lossless (FLAC)").tag(PreparedAudioMode.lossless.rawValue)
                    }
                    .settingsDescription("Compatible preserves supported FLAC and Dolby tracks with AAC stereo. Lossless also converts other supported audio to FLAC. Binaural uses AAC stereo. Applies to the next prepared video.")
                    Toggle("Avoid video re-encoding", isOn: Binding(
                        get: { !controller.allowVideoConversion },
                        set: { controller.setVideoConversionAllowed(!$0) }))
                    .settingsDescription("When enabled, keep original video or remux it; audio may still be re-encoded. Upscale and Clean up & upscale are unavailable. Enabling this reloads any video being re-encoded as Original at the current position.")
                    Toggle("Prefer higher quality", isOn: Binding(
                        get: { controller.preferQuality },
                        set: { controller.setPreferQuality($0) }))
                    .settingsDescription("Automatic selection favors quality within your re-encoding preference, even if more processing is needed. Applies to the next load or source change; enhancements are unchanged.")
                }
            }
            if page == .upscaling {
                Section("Upscaling") {
                    UpscalerRankingList(ranking: Binding(
                        get: { upscalerRanking },
                        set: { upscalerRanking = $0; VideoUpscaler.saveRanking($0, defaults: preferences) }),
                        modelReady: controller.superResolutionModelReady)
                    .settingsDescription("Before upscaling, AirThrow chooses the first available option compatible with the video. Move an AI option above Automatic to prefer it. Applies to the next load.")
                    if SuperResolutionSupport.unavailableReason(.standard) == nil && !controller.superResolutionModelReady {
                        Button(controller.downloadingSuperResolutionModel ? "Downloading model…" : "Download Standard model") {
                            Task { await controller.downloadSuperResolutionModel() }
                        }
                        .disabled(controller.downloadingSuperResolutionModel)
                        .settingsDescription("macOS downloads and manages the model. It is not included in AirThrow.")
                        if let error = controller.superResolutionDownloadError {
                            Text(error).font(.caption).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if availableUpscalers.contains(where: \.isAI) {
                        Text("AI models are experimental. Detail and colors may change. Output is SDR, up to 60 fps.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Picker("AI preparation", selection: $aiBeforePlayback) {
                        Text("During playback").tag(false)
                        Text("Complete before playback").tag(true)
                    }
                    .settingsDescription("Applies to the next load when an AI model handles Upscale or Clean up. " + (aiBeforePlayback
                         ? "The full video is converted before it becomes ready. Startup can take longer and uses more temporary storage."
                         : "Playback can wait for new segments if this Mac cannot prepare them fast enough. Some sources require complete preparation."))
                }
            }
            if page == .cleanup {
                Section("Cleanup") {
                    Picker("Noise reduction", selection: $noiseReduction) {
                        Text("Automatic").tag(CleanupNoiseReduction.automatic.rawValue)
                    if #available(macOS 26, *) {
                            Text("GPU (Core Image)").tag(CleanupNoiseReduction.gpu.rawValue)
                        }
                        Text("FFmpeg (CPU)").tag(CleanupNoiseReduction.ffmpeg.rawValue)
                        Text(TemporalNoiseFilterSupport.unavailableReason == nil
                             ? "Apple temporal noise filter (experimental)"
                             : "Apple temporal noise filter (Not supported)")
                            .tag(CleanupNoiseReduction.appleTemporal.rawValue)
                            .disabled(TemporalNoiseFilterSupport.unavailableReason != nil)
                    }
                    .settingsDescription("Applies to the next load when you choose Clean up and upscale in Video options. Debanding remains enabled with either method.")
                    if let reason = TemporalNoiseFilterSupport.unavailableReason {
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if page == .storage {
                Section("Prepared video storage") {
                    Picker("Maximum preparation space", selection: $preparationGiB) {
                        ForEach([1, 2, 4, 8, 16, 32, 64], id: \.self) { value in
                            Text("\(value) GB").tag(value)
                        }
                    }
                    .settingsDescription("Copies video in parts within this space limit. Audio may be converted per part; indexed Matroska text subtitles remain selectable. Works with local files and compatible remote shares.")
                    if !retainAll {
                        Picker("Playback cache window", selection: $windowSeconds) {
                            Text("30 seconds").tag(30)
                            Text("1 minute").tag(60)
                            Text("2 minutes").tag(120)
                            Text("5 minutes").tag(300)
                            Text("10 minutes").tag(600)
                        }
                        .settingsDescription("Faster preparation can buffer beyond this window, up to the preparation space limit. Changes apply to the next load.")
                    }
                    Toggle("Keep all prepared video", isOn: $retainAll)
                        .settingsDescription("Keep prepared segments instead of discarding older ones, within the preparation space limit.")
                    Toggle("Prepare the whole file before playback", isOn: $completeFile)
                        .settingsDescription("Compatibility backup. Uses more space and delays playback; applies to the next load.")
                }
            }
            if page == .catalogs {
                Section("Xtream catalogs") {
                    Toggle("Save catalogs between app launches", isOn: Binding(
                        get: { controller.saveXtreamCatalogs },
                        set: { controller.setSaveXtreamCatalogs($0) }))
                    .settingsDescription("Reuse downloaded Live, Films and Series catalogs when reopening AirThrow. Use Refresh to update them. Turning this off removes saved catalogs.")
                }
            }
            if page == .cookies {
                Section("Cookies") {
                    CookieSourceView(cookieStatus: cookieStatus)
                }
            }
            if page == .debug {
                Section("Debug") {
                    Toggle("Play locally with AVPlayer", isOn: Binding(
                        get: { controller.localDebugPlayback }, set: { controller.setLocalDebugPlayback($0) }))
                        .disabled(controller.player.isExternalPlaybackActive)
                    .settingsDescription("Use the same player, loading, seeking and source switching in a local video window. Changing output stops the current video. Disconnect AirPlay first. This session-only mode does not emulate the receiver or network transport.")
                    Toggle("Record playback log", isOn: Binding(
                        get: { controller.playbackLogEnabled }, set: { controller.setPlaybackLogEnabled($0) }))
                    .settingsDescription("Save playback timing, buffering, codec and preparation diagnostics on this Mac. Excludes video titles, source URLs and credentials. Keeps up to 4 MB across two files.")
                    Button("Show playback logs in Finder") {
                        Task { await controller.showPlaybackLogs() }
                    }
                    .disabled(!controller.playbackLogEnabled && !FileManager.default.fileExists(atPath: controller.playbackLogURL.path))
                    if controller.playbackLogFailed {
                        Text("Could not write the playback log. Check available disk space and enable logging again.")
                            .font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .background(Color(nsColor: .windowBackgroundColor))
        .settingsScrollEdgeEffect()
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            cookieStatus.discoverBrowsers()
            upscalerRanking = VideoUpscaler.ranking(preferences)
        }
    }

    private var availableUpscalers: [VideoUpscaler] {
        upscalerRanking.filter { SuperResolutionSupport.unavailableReason($0) == nil }
    }

}

/// Four ordered choices with visible, keyboard-accessible move controls.
private struct UpscalerRankingList: View {
    @Binding var ranking: [VideoUpscaler]
    var modelReady: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preference order").font(.headline)
            ForEach(Array(ranking.enumerated()), id: \.element) { index, backend in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backend.shortLabel)
                        Text(detail(backend))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(backend.shortLabel), preference \(index + 1). \(detail(backend))")
                    HStack(spacing: 4) {
                        moveButton(backend, index: index, delta: -1)
                        moveButton(backend, index: index, delta: 1)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func moveButton(_ backend: VideoUpscaler, index: Int, delta: Int) -> some View {
        let direction = delta < 0 ? "up" : "down"
        return Button {
            let destination = index + delta
            guard ranking.indices.contains(destination) else { return }
            ranking.swapAt(index, destination)
        } label: {
            Image(systemName: delta < 0 ? "chevron.up" : "chevron.down")
        }
        .buttonStyle(.bordered).controlSize(.small)
        .disabled(!ranking.indices.contains(index + delta))
        .help("Move \(backend.shortLabel) \(direction)")
        .accessibilityLabel("Move \(backend.shortLabel) \(direction)")
    }

    private func detail(_ backend: VideoUpscaler) -> String {
        if SuperResolutionSupport.unavailableReason(backend) != nil {
            return "Unavailable on this Mac · skipped"
        }
        switch backend {
        case .automatic: return "Hardware scaling when compatible; otherwise CPU scaling."
        case .lanczos: return "CPU scaling with the Lanczos filter."
        case .lowLatency: return "Apple AI, optimized for speed."
        case .standard: return modelReady ? "Apple AI · model downloaded." : "Download required · skipped until ready."
        }
    }
}

private extension View {
    func settingsDescription(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            self
            Text(description)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    func settingsScrollEdgeEffect() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }
}

private struct CookieSourceView: View {
    @ObservedObject var cookieStatus: CookieStatusModel
    @AppStorage(WebsiteCookiePreference.modeKey) private var cookieMode = "none"
    @AppStorage(WebsiteCookiePreference.browserKey) private var cookieBrowser = WebsiteCookiePreference.defaultBrowser
    @AppStorage(WebsiteCookiePreference.filePathKey) private var cookieFilePath = ""
    @AppStorage(WebsiteCookiePreference.servicesKey) private var cookieServices = WebsiteCookiePreference.allServices

    init(cookieStatus: CookieStatusModel) {
        WebsiteCookiePreference.prepare()
        self.cookieStatus = cookieStatus
    }

    var body: some View {
        Picker("Cookies from", selection: $cookieMode) {
            Text("None").tag("none")
            Text("Browser").tag("browser")
            Text("Cookies file").tag("file")
        }
        .pickerStyle(.menu)
        .settingsDescription(sourceDescription)
        .task(id: probeKey) { refresh() }
        if cookieMode == "browser" {
            Picker("Browser", selection: $cookieBrowser) {
                if !cookieStatus.installedBrowsers.contains(cookieBrowser) {
                    Text("\(browserName(cookieBrowser)) (not installed)").tag(cookieBrowser)
                }
                ForEach(cookieStatus.installedBrowsers, id: \.self) { browser in
                    Text(browserName(browser)).tag(browser)
                }
            }
            .pickerStyle(.menu)
            HStack {
                Text("Services")
                Spacer()
                Menu {
                    ForEach(WebsiteService.allCases, id: \.self) { service in
                        Toggle(service.title, isOn: Binding(
                            get: { selectedServices.contains(service) },
                            set: { included in
                                var services = selectedServices
                                if included { services.insert(service) } else { services.remove(service) }
                                cookieServices = WebsiteService.allCases.filter { services.contains($0) }
                                    .map(\.rawValue).joined(separator: ",")
                            }))
                    }
                } label: { Text(serviceSelectionLabel) }
                .accessibilityLabel("Services to extract cookies for")
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            if selectedServices.isEmpty {
                Text("Select a service to use its browser cookies.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(WebsiteService.allCases.filter { selectedServices.contains($0) }, id: \.self) { service in
                browserStatus(service)
            }
        }
        if cookieMode == "file" {
            HStack {
                Text(cookieFilePath.isEmpty ? "No file selected" : (cookieFilePath as NSString).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(cookieFilePath.isEmpty ? .secondary : .primary)
                Spacer()
                Button("Choose…") { chooseCookiesFile() }
                    .accessibilityLabel("Choose cookies file")
            }
            fileStatus
        }
        if selectedSource != .none, cookieMode == "file" || !selectedServices.isEmpty {
            Button("Recheck") { refresh() }
                .disabled(isChecking)
        }
    }

    private var sourceDescription: String {
        let explanation = cookieMode == "file"
            ? "Recognized services are detected automatically. Only the loaded website’s cookies are used."
            : "Public links work without cookies. Browser extraction reads only the selected services."
        return [explanation,
                cookieMode == "browser" ? "Safari needs Full Disk Access; Chrome-family browsers may ask for Keychain access." : nil,
                cookieMode != "none" ? "Changes apply to the next load. Detected cookies do not guarantee sign-in or receiver playback." : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    private var selectedServices: Set<WebsiteService> { WebsiteCookiePreference.selectedServices(cookieServices) }
    private var serviceSelectionLabel: String {
        if selectedServices.isEmpty { return "No services" }
        if selectedServices.count == WebsiteService.allCases.count { return "All services" }
        if selectedServices.count == 1 { return WebsiteService.allCases.first { selectedServices.contains($0) }!.title }
        return "\(selectedServices.count) services"
    }
    private var probeKey: String { "\(cookieMode)|\(cookieBrowser)|\(cookieFilePath)|\(cookieServices)" }
    private var selectedSource: YouTubeCookies {
        switch cookieMode {
        case "browser": return YouTubeCookies.supportedBrowsers.contains(cookieBrowser) ? .browser(cookieBrowser) : .none
        case "file": return cookieFilePath.hasPrefix("/") ? .file(URL(fileURLWithPath: cookieFilePath)) : .none
        default: return .none
        }
    }
    private var isChecking: Bool {
        cookieStatus.fileCheck == .checking || cookieStatus.checks.values.contains(.checking)
    }
    private func refresh() {
        cookieStatus.discoverBrowsers()
        cookieStatus.refreshSelection(source: selectedSource, services: selectedServices)
    }

    @ViewBuilder private var fileStatus: some View {
        switch cookieStatus.fileCheck {
        case .idle: EmptyView()
        case .checking: checkingLabel("Reading cookies file…")
        case .result(.unavailable):
            statusLabel("Cannot read that cookies file.", color: .red, symbol: "xmark.circle.fill")
        case .result(.loaded(let summaries)):
            if summaries.isEmpty {
                statusLabel("No supported service cookies found. Choose a Netscape cookies.txt file.",
                            symbol: "info.circle")
            }
            ForEach(summaries, id: \.service) { summary in
                HStack {
                    Text(summary.service.title)
                    Spacer()
                    Text("\(cookieCountLabel(summary.cookieCount)) · \(summary.hasSession ? "Session found" : "No session marker")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func browserStatus(_ service: WebsiteService) -> some View {
        switch cookieStatus.checks[service] ?? .idle {
        case .idle: EmptyView()
        case .checking: checkingLabel("\(service.title): checking…")
        case .result(let status):
            switch status {
            case .none: EmptyView()
            case .loaded(let count):
                statusLabel("\(service.title): \(cookieCountLabel(count)) · Session found", symbol: "checkmark.circle")
            case .noSession:
                statusLabel("\(service.title): no session found", symbol: "person.crop.circle.badge.questionmark")
            case .permissionDenied:
                statusLabel("\(service.title): allow \(cookieBrowser == "safari" ? "Full Disk Access" : "Keychain access"), then recheck.",
                            color: .red, symbol: "xmark.circle.fill")
            case .notInstalled:
                statusLabel("\(browserName(cookieBrowser)) is not installed.", color: .red, symbol: "xmark.circle.fill")
            case .unavailable:
                statusLabel("\(service.title): could not read browser cookies.", color: .red, symbol: "xmark.circle.fill")
            }
        }
    }
    private func cookieCountLabel(_ count: Int) -> String {
        "\(count) \(count == 1 ? "cookie" : "cookies")"
    }
    private func checkingLabel(_ message: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func statusLabel(_ message: String, color: Color = .secondary, symbol: String) -> some View {
        Label { Text(message).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol) }
            .font(.caption).foregroundStyle(color)
    }
    private func browserName(_ browser: String) -> String {
        switch browser {
        case "brave": "Brave"
        case "chrome": "Google Chrome"
        case "chromium": "Chromium"
        case "edge": "Microsoft Edge"
        case "firefox": "Firefox"
        case "opera": "Opera"
        case "safari": "Safari"
        case "vivaldi": "Vivaldi"
        case "whale": "Whale"
        default: browser.capitalized
        }
    }
    private func chooseCookiesFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Netscape cookies.txt file. Supported services are detected automatically."
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let url = panel.url { cookieFilePath = url.path }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }
}
