import SwiftUI
import AppKit
import UniformTypeIdentifiers
#if SWIFT_PACKAGE
import AirThrowCore
#endif

/// The loaded item's video options: one compact, contextual popover for video
/// source, audio track, and Mac-side enhancement. Source changes reload the
/// item at its current position and play/pause state on the shared player, keeping the current
/// receiver; neither asserts receiver playback. Source shows only the selectors
/// for which the link offers alternatives.
struct VideoMenuView: View {
    @ObservedObject var controller: PlaybackController
    @Environment(\.isEnabled) private var isEnabled
    @SwiftUI.State private var showingOptions = false
    @SwiftUI.State private var escape = VideoMenuEscape()
    @SwiftUI.State private var subtitlePicker = SubtitlePickerRequest()
    @SwiftUI.State private var draftVideo = "automatic"
    @SwiftUI.State private var draftAction: EnhancementAction = .original
    @SwiftUI.State private var draftOutput4K = false
    @SwiftUI.State private var draftAudioDelay = 0.0
    @SwiftUI.State private var draftNightMode = false
    @SwiftUI.State private var draftRecognizeImages = false
    @SwiftUI.State private var draftBinaural = false
    @SwiftUI.State private var audioExpanded = false
    @SwiftUI.State private var subtitlesExpanded = false
    @SwiftUI.State private var draftSourceIDs: [String] = []
    private var status: PlaybackSnapshot { controller.snapshot }
    private var sources: [SourceOptionSnapshot] { status.sources ?? [] }
    private var audioOptions: [AudioOptionSnapshot] { status.audioOptions ?? [] }
    private var subtitleOptions: [SubtitleOptionSnapshot] { status.subtitleOptions ?? [] }
    private var enhancement: VideoEnhancement { status.videoEnhancement ?? .original }
    private var upscaler: VideoUpscaler { status.videoUpscaler ?? .automatic }
    private var enhancementAction: EnhancementAction { .from(controller.requestedEnhancement) }
    private var audioSelection: String { status.selectedAudioID ?? "" }
    private var subtitleSelection: String { status.selectedSubtitleID ?? "" }

    /// Show one row per visible quality and processing path. Upstream formats
    /// can differ by codec or bitrate while producing identical chooser labels;
    /// their best available representative keeps the list compact. Audio variants
    /// of one presentation also belong to the separate audio picker.
    private var videoOptions: [SourceOptionSnapshot] {
        var representatives: [SourceOptionSnapshot] = []
        var indexByPresentation: [String: Int] = [:]
        for source in sources {
            let key = presentationKey(source)
            guard let index = indexByPresentation[key] else {
                indexByPresentation[key] = representatives.count
                representatives.append(source)
                continue
            }
            if representatives[index].unavailableReason != nil, source.unavailableReason == nil {
                representatives[index] = source
            }
        }
        return representatives
    }

    private func presentationKey(_ source: SourceOptionSnapshot) -> String {
        "\(source.quality)#\(source.playbackPath.rawValue)#\(source.isAdaptive == false ? source.bitrate ?? 0 : 0)"
    }

    /// The chosen presentation's representative, or "automatic" when nothing
    /// is explicitly selected.
    private var videoSelection: String {
        guard let selected = sources.first(where: { $0.id == status.selectedSourceID })
        else { return "automatic" }
        let key = presentationKey(selected)
        return videoOptions.first { presentationKey($0) == key }?.id ?? "automatic"
    }

    private var isLive: Bool { status.isLive }
    private var mediaReady: Bool {
        status.playbackPath != nil || (status.state == .failed && status.videoEnhancement != nil && !sources.isEmpty)
    }
    private var canChooseOutput: Bool { controller.allowVideoConversion && mediaReady && !isLive && draftAction != .original }
    private var requires4K: Bool {
        controller.requires4KOutput(for: draftVideo == videoSelection ? nil : draftVideo)
    }
    private func canUpscale(output4K: Bool) -> Bool {
        controller.canUpscale(output4K: output4K, sourceID: draftVideo == videoSelection ? nil : draftVideo)
    }
    private func normalizeUpscaleOutput() {
        if !controller.allowVideoConversion { draftAction = .original }
        if requires4K || (draftAction == .upscale && !canUpscale(output4K: false)) {
            draftOutput4K = true
        }
        if draftAction == .upscale && !canUpscale(output4K: true) { draftAction = .original }
    }
    private var cleanupOnly: Bool {
        draftAction == .cleanUpUpscale
            && controller.sourceHeight(for: draftVideo == videoSelection ? nil : draftVideo) == (draftOutput4K ? 2160 : 1080)
    }
    private var hasChanges: Bool {
        draftVideo != videoSelection || draftAction != enhancementAction
            || (draftAction != .original && draftOutput4K != controller.requestedOutput4K)
            || draftProcessing != controller.audioProcessing
            || draftRecognizeImages != controller.requestedImageRecognition
    }
    private var audioSummary: String {
        [draftAudioDelay == 0 ? nil : String(format: "%+.2f s", draftAudioDelay),
         draftNightMode ? "Night" : nil, draftBinaural ? "Binaural" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
    private var draftProcessing: AudioProcessingOptions {
        AudioProcessingOptions(delaySeconds: draftAudioDelay, nightMode: draftNightMode, binaural: draftBinaural)
    }

    private var outputHelp: String {
        if isLive { return "Enhancement is available only for on-demand video." }
        if draftAction == .original { return "Choose an enhancement to change the output resolution." }
        if requires4K { return "This source is above 1080p, so enhancement uses 4K." }
        return "Choose the output resolution."
    }

    private var outputExplanation: String {
        if !controller.allowVideoConversion { return "Turn off Avoid video re-encoding in Settings to use enhancements." }
        if isLive { return "Enhancement is available only for on-demand video." }
        if !mediaReady { return "Video options become available when the source is ready." }
        if draftAction == .upscale && !canUpscale(output4K: true) { return "The source is already 4K or higher. Upscaling is unavailable." }
        if draftAction == .upscale && !canUpscale(output4K: false) {
            return "The source is already 1080p. Upscale uses 4K."
        }
        if cleanupOnly { return "Clean up keeps this source at its original resolution." }
        if draftAction == .original { return "Choose an enhancement to enable output resolution." }
        if requires4K { return "This source requires 4K output and a compatible receiver." }
        return "4K needs a compatible receiver."
    }

    /// The chosen source, independent of any prepared output quality.
    private var sourceLabel: String {
        guard let id = status.selectedSourceID,
              let source = sources.first(where: { $0.id == id }) else { return "Automatic" }
        return source.quality.replacingOccurrences(of: " maximum (adaptive)", with: "")
    }

    private var menuLabel: String {
        if enhancement != .original { return "\(enhancement.label) · \(upscaler.shortLabel)" }
        if videoOptions.count > 1 { return sourceLabel }
        if let quality = status.quality { return "Original · \(quality)" }
        return "Original"
    }

    private var helpText: String {
        if isLive {
            return "Enhancement is only for on-demand video. This live stream can only change source quality."
        }
        var text = "Choose this video's source, audio, subtitles, and enhancement. The upscaler order is in Settings. Video or enhancement changes keep your position and play/pause state; native track changes stay on the current item. 4K needs a compatible receiver."
        if let note = controller.upscalerNote { text += " " + note }
        return text
    }

    var body: some View {
        Button {
            if !showingOptions {
                subtitlePicker.cancel()
                resetDraft()
            }
            showingOptions.toggle()
        } label: {
            HStack(spacing: 4) {
                Text("Video: \(menuLabel)").lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .controlSize(.small)
        .disabled(showingOptions || (!mediaReady && videoOptions.count < 2))
        .help(helpText)
        .accessibilityLabel("Video options")
        .accessibilityValue(menuLabel)
        .popover(isPresented: $showingOptions,
                 attachmentAnchor: .point(.bottomLeading), arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                if videoOptions.count > 1 || audioOptions.count > 1 || subtitleOptions.count > 1 {
                    Text("Source").font(.subheadline.weight(.medium))
                    if videoOptions.count > 1 {
                        HStack(spacing: 8) {
                            Text("Video").font(.caption)
                            Spacer(minLength: 0)
                            Picker("Video", selection: $draftVideo) {
                                Text("Automatic").tag("automatic")
                                ForEach(videoOptions) { option in
                                    Text(videoRow(option))
                                        .tag(option.id)
                                        .disabled(option.unavailableReason != nil)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                    }
                    if audioOptions.count > 1 {
                        HStack(spacing: 8) {
                            Text("Audio").font(.caption)
                            Spacer(minLength: 0)
                            Picker("Audio", selection: Binding(get: { audioSelection }, set: { chooseAudio($0) })) {
                                if status.selectedAudioID == nil {
                                    Text("Choose audio").tag("").disabled(true)
                                }
                                ForEach(audioOptions) { option in
                                    Text(audioRow(option))
                                        .tag(option.id)
                                        .disabled(option.unavailableReason != nil)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .disabled(status.state == .loading)
                        }
                    }
                    Divider()
                }
                DisclosureGroup(isExpanded: $audioExpanded) {
                    Stepper(value: $draftAudioDelay, in: -3...3, step: 0.05) {
                        Text("Delay: " + String(format: "%+.2f s", draftAudioDelay)).font(.caption.monospacedDigit())
                    }
                    .disabled(isLive || draftAction != .original)
                    .help("Positive values play audio later; negative values play it earlier.")
                    Toggle("Night mode", isOn: $draftNightMode)
                        .toggleStyle(.checkbox)
                        .disabled(isLive || draftAction != .original)
                    Toggle("Binaural headphones", isOn: $draftBinaural)
                        .toggleStyle(.checkbox)
                        .disabled(isLive || draftAction != .original)
                        .help("Measured virtual speakers for labelled 5.1 or 7.1 tracks. Produces AAC stereo for headphones; spatial effect varies by listener.")
                } label: {
                    HStack {
                        Text("Audio adjustments")
                        Spacer()
                        if draftProcessing.isActive {
                            Text(audioSummary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .help("Original file-based video only. Audio is re-encoded as needed; positive delay plays audio later.")
                DisclosureGroup("Subtitles", isExpanded: $subtitlesExpanded) {
                    if subtitleOptions.count > 1 {
                        HStack(spacing: 8) {
                            Text("Subtitles").font(.caption)
                            Spacer(minLength: 0)
                            Picker("Subtitles", selection: Binding(get: { subtitleSelection }, set: { chooseSubtitle($0) })) {
                                if status.selectedSubtitleID == nil {
                                    Text("Choose subtitles").tag("").disabled(true)
                                }
                                ForEach(subtitleOptions) { option in
                                    Text(option.label).tag(option.id)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .disabled(status.state == .loading)
                            .accessibilityLabel("Subtitles")
                        }
                    }
                    Toggle("Recognize Blu-ray subtitles (OCR)", isOn: $draftRecognizeImages)
                        .toggleStyle(.checkbox)
                        .disabled(isLive)
                        .help("PGS only, using rolling preparation on this Mac. Recognition may contain errors. Changing this reloads the video.")
                    if controller.canAddExternalSubtitles {
                        Button(controller.externalSubtitles == nil ? "Add Subtitles…" : "Replace Subtitles…") {
                            chooseExternalSubtitles()
                        }
                        .controlSize(.small)
                        if controller.externalSubtitles != nil {
                            Button("Remove External Subtitles") {
                                Task {
                                    do { try await controller.setExternalSubtitles(nil) }
                                    catch { controller.displayError(error) }
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Divider()
                if let height = status.reportedVideoHeight {
                    Text("Player reports \(height)p").font(.caption).foregroundStyle(.secondary)
                } else if videoOptions.count > 1 {
                    Text("Playing resolution unavailable").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Text("Enhancement").font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    if let height = controller.sourceHeight(for: draftVideo == videoSelection ? nil : draftVideo) {
                        Text("Source " + String(Int(min(height.rounded(), 100_000))) + "p")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Picker("Enhancement", selection: $draftAction) {
                    ForEach(EnhancementAction.allCases, id: \.self) { option in
                        Text(option.label).tag(option)
                            .disabled((option != .original && !controller.allowVideoConversion)
                                      || (option == .upscale && !canUpscale(output4K: true)))
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .disabled(!mediaReady || isLive || draftProcessing.isActive)
                if draftAction != .original && !cleanupOnly {
                    Text("Upscaling follows the model order in Settings. If a model cannot process this video, the next one is used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Output")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(canChooseOutput ? Color.primary : Color.secondary)
                UpscaleOutputPicker(output4K: $draftOutput4K,
                    allow1080: canChooseOutput && !requires4K
                        && (draftAction != .upscale || canUpscale(output4K: false)),
                    allow4K: canChooseOutput
                        && (draftAction != .upscale || canUpscale(output4K: true)))
                .frame(maxWidth: .infinity)
                .help(outputHelp)
                Text(outputExplanation)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 280, alignment: .leading)
        }
        .onChange(of: showingOptions) { _, isPresented in
            if isPresented {
                escape.start { showingOptions = false }
            } else {
                escape.stop()
                // Closing the popover applies. Escape discards and must not
                // restart preparation.
                if subtitlePicker.consumeDismissal() {
                    presentSubtitlesWhenReady()
                } else if escape.discard {
                    escape.discard = false
                    resetDraft()
                } else {
                    applyDraft()
                }
            }
        }
        .onChange(of: status) { _, _ in
            if !showingOptions { presentSubtitlesWhenReady() }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { subtitlePicker.cancel() }
        }
        .onDisappear {
            escape.stop()
            subtitlePicker.cancel()
        }
        .onChange(of: sources.map(\.id)) { _, _ in
            if showingOptions { resetDraft() }
        }
        .onChange(of: draftVideo) { _, _ in
            normalizeUpscaleOutput()
        }
        .onChange(of: draftAction) { _, _ in normalizeUpscaleOutput() }
        .onChange(of: controller.allowVideoConversion) { _, _ in normalizeUpscaleOutput() }
        .onChange(of: controller.sourceHeight(for: draftVideo == videoSelection ? nil : draftVideo)) { _, _ in
            if showingOptions { normalizeUpscaleOutput() }
        }
    }

    private func videoRow(_ source: SourceOptionSnapshot) -> String {
        [source.quality.replacingOccurrences(of: " maximum (adaptive)", with: " max (adaptive)"),
         source.isAdaptive == false ? source.bitrate.map { String(format: "%.2f Mbps", $0 / 1000) } : nil,
         source.playbackPath.label, source.unavailableReason]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func audioRow(_ option: AudioOptionSnapshot) -> String {
        [option.label, option.unavailableReason].compactMap { $0 }.joined(separator: " · ")
    }

    private func resetDraft() {
        draftVideo = videoSelection
        draftAction = enhancementAction
        draftOutput4K = controller.requestedOutput4K
        draftAudioDelay = controller.audioProcessing.delaySeconds
        draftNightMode = controller.audioProcessing.nightMode
        draftRecognizeImages = controller.requestedImageRecognition
        draftBinaural = controller.audioProcessing.binaural
        audioExpanded = controller.audioProcessing.isActive
        subtitlesExpanded = controller.requestedImageRecognition || controller.externalSubtitles != nil
        draftSourceIDs = sources.map(\.id)
    }

    private func applyDraft() {
        controller.perform { try commitDraft() }
    }

    private func commitDraft() throws {
        // Stop/replacement can dismiss the popover too. Only commit a draft
        // that still belongs to the same source session.
        guard hasChanges, mediaReady, draftSourceIDs == sources.map(\.id) else { return }
        try controller.applyVideoOptions(
            sourceID: draftVideo == videoSelection ? nil : draftVideo,
            enhancement: draftAction.enhancement(output4K: draftOutput4K),
            output4K: draftOutput4K, audioProcessing: draftProcessing, recognizeImageSubtitles: draftRecognizeImages)
    }

    private func chooseAudio(_ id: String) {
        guard id != audioSelection else { return }
        controller.perform { try controller.selectAudio(id) }
    }

    private func chooseExternalSubtitles() {
        do {
            try subtitlePicker.begin(controller: controller) { try commitDraft() }
            showingOptions = false
        } catch { controller.displayError(error) }
    }

    private func presentSubtitlesWhenReady() {
        guard isEnabled else { subtitlePicker.cancel(); return }
        guard let session = subtitlePicker.takeReadySession(controller: controller) else { return }
        guard let window = NSApp.keyWindow, window.isVisible else { subtitlePicker.cancel(); return }
        let panel = NSOpenPanel()
        panel.title = "Choose Subtitles"
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = false
        panel.allowedContentTypes = ["srt", "vtt", "ass", "ssa"].compactMap { UTType(filenameExtension: $0) }
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let file = panel.url else { return }
            Task {
                do { try await controller.setExternalSubtitles(file, forSession: session) }
                catch { controller.displayError(error) }
            }
        }
        panel.beginSheetModal(for: window, completionHandler: completion)
    }

    private func chooseSubtitle(_ id: String) {
        guard id != subtitleSelection else { return }
        controller.perform { try controller.selectSubtitle(id) }
    }
}

/// A draft can reload the item. Bind the picker to that load and wait for
/// readiness; Stop or a newer source must never retarget a pending picker.
@MainActor
struct SubtitlePickerRequest {
    private var session: UUID?
    var isPending: Bool { session != nil }
    private var appliedDraft = false

    mutating func begin(controller: PlaybackController, applyDraft: () throws -> Void) rethrows {
        try applyDraft()
        session = controller.subtitleImportSessionID
        appliedDraft = true
    }

    mutating func cancel() {
        session = nil
        appliedDraft = false
    }

    mutating func consumeDismissal() -> Bool {
        defer { appliedDraft = false }
        return appliedDraft
    }

    mutating func takeReadySession(controller: PlaybackController) -> UUID? {
        guard let session else { return nil }
        guard session == controller.subtitleImportSessionID, controller.snapshot.state != .failed else {
            self.session = nil
            return nil
        }
        guard controller.canAddExternalSubtitles else { return nil }
        self.session = nil
        return session
    }
}

/// Escape must cancel the popover before SwiftUI treats the dismissal as Apply.
/// A menu that is already tracking keeps the key so its own menu can close.
@MainActor
private final class VideoMenuEscape {
    var discard = false
    private var monitor: Any?

    func start(_ dismiss: @escaping () -> Void) {
        stop()
        discard = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat else { return event }
            if RunLoop.current.currentMode == .eventTracking { return event }
            self?.discard = true
            dismiss()
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The two finite actions the chooser exposes, independent of output height.
/// A picked action resolves against `enhancementOutput4K`; the reverse mapping
/// collapses the four `VideoEnhancement` cases for the picker selection.
private enum EnhancementAction: CaseIterable, Hashable {
    case original
    case upscale
    case cleanUpUpscale

    var label: String {
        switch self {
        case .original: "Original"
        case .upscale: "Upscale"
        case .cleanUpUpscale: "Clean up"
        }
    }

    static func from(_ enhancement: VideoEnhancement) -> EnhancementAction {
        switch enhancement {
        case .original: .original
        case .upscale1080, .upscale4K: .upscale
        case .cleanup1080, .cleanup4K: .cleanUpUpscale
        }
    }

    func enhancement(output4K: Bool) -> VideoEnhancement {
        switch self {
        case .original: .original
        case .upscale: output4K ? .upscale4K : .upscale1080
        case .cleanUpUpscale: output4K ? .cleanup4K : .cleanup1080
        }
    }
}

/// SwiftUI's segmented Picker does not honor per-option disabled state on macOS.
/// Keep selection in SwiftUI and let the native control enforce availability.
private struct UpscaleOutputPicker: NSViewRepresentable {
    @Binding var output4K: Bool
    var allow1080: Bool
    var allow4K: Bool

    func makeCoordinator() -> Coordinator { Coordinator(output4K: $output4K) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: ["1080p", "4K"], trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.choose(_:)))
        control.segmentDistribution = .fill
        control.setAccessibilityLabel("Output resolution")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.output4K = $output4K
        control.selectedSegment = output4K ? 1 : 0
        control.isEnabled = allow1080 || allow4K
        control.setEnabled(allow1080, forSegment: 0)
        control.setEnabled(allow4K, forSegment: 1)
    }

    @MainActor final class Coordinator: NSObject {
        var output4K: Binding<Bool>
        init(output4K: Binding<Bool>) { self.output4K = output4K }
        @objc func choose(_ sender: NSSegmentedControl) {
            guard sender.selectedSegment >= 0,
                  sender.isEnabled(forSegment: sender.selectedSegment) else { return }
            output4K.wrappedValue = sender.selectedSegment == 1
        }
    }
}
