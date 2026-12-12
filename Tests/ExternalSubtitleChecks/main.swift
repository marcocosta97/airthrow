import Foundation
import AVFoundation
import Metal
import AirThrowCore

@main
@MainActor
struct ExternalSubtitleChecks {
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try value() else { throw NSError(domain: "ExternalSubtitleChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() async {
        do { try await run() }
        catch { print("FAIL external subtitles: \(error)"); exit(1) }
    }
    static func waitUntil(line: Int = #line, _ predicate: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(25)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try check(predicate(), "Controller subtitle transition timed out at line \(line)")
    }
    static func run() async throws {
        let srt = "1\r\n00:00:02,000 --> 00:00:08,000\r\nAcross a boundary\r\n\r\n2\r\n00:00:06,000 --> 00:00:07,000\r\nOverlapping cue\r\n"
        let subtitles = try ExternalSubtitles(data: Data(srt.utf8), name: "Synthetic captions")
        try check(subtitles.cues.count == 2, "SRT cue parsing")
        let later = String(decoding: try subtitles.segment(start: 6, end: 12, mediaTimestamp: 16), as: UTF8.self)
        try check(later.contains("Across a boundary") && later.contains("Overlapping cue"), "Seek lost crossing/overlapping cues")
        try check(later.contains("LOCAL:00:00:06.000,MPEGTS:1440000"), "Subtitle clock mapping")
        try check(!String(decoding: try subtitles.segment(start: 8, end: 12, mediaTimestamp: 18), as: UTF8.self).contains("Across a boundary"), "Cue leaked past its end")
        let vtt = try ExternalSubtitles(data: Data("\u{feff}WEBVTT\n \t\nNOTE\tprivate header\nignored\n \ncaption-id\n00:01.000 --> 00:02.000 align:start\nHello\n".utf8))
        try check(vtt.cues.count == 1 && !String(decoding: vtt.webVTT, as: UTF8.self).contains("private header"), "WebVTT header/NOTE filtering")
        try check(String(decoding: vtt.webVTT, as: UTF8.self).contains("align:start"), "WebVTT positioning lost")
        let positioned = try ExternalSubtitles(data: Data("WEBVTT\n\n00:01.000 --> 00:08.000 line:20%,start position:30%,line-left size:60% align:start vertical:rl\nPositioned\n".utf8))
        let positionedSeek = String(decoding: try positioned.segment(start: 6, end: 12, mediaTimestamp: 16), as: UTF8.self)
        try check(positionedSeek.contains("line:20%,start position:30%,line-left size:60% align:start vertical:rl"), "Seek stripped WebVTT settings")
        let ass = """
        [Script Info]
        PlayResX: 640
        PlayResY: 360
        [V4+ Styles]
        Format: Name, Alignment, MarginL, MarginR, MarginV
        Style: Default,7,32,32,18
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:02.00,0:00:08.00,Default,,0,0,0,,{\\an9\\pos(480,72)}Hello, {\\i1}world{\\i0}\\NSecond <literal>
        Dialogue: 0,0:00:06.00,0:00:07.00,Default,,0,0,0,,Margin
        """
        let assTrack = try ExternalSubtitles(data: Data(ass.utf8))
        let assSeek = String(decoding: try assTrack.segment(start: 6, end: 12, mediaTimestamp: 16), as: UTF8.self)
        try check(assTrack.cues.count == 2 && assSeek.contains("line:20.000%,start position:75.000%,line-right align:end") && assSeek.contains("Hello, <i>world</i>\nSecond &lt;literal&gt;"), "ASS text, static position or overlapping seek failed")
        try check(assSeek.contains("line:5.000%,start position:5.000%,line-left align:start"), "ASS style margins/alignment failed")
        let ssa = ass.replacingOccurrences(of: "[V4+ Styles]", with: "[V4 Styles]").replacingOccurrences(of: "Default,7,", with: "Default,5,")
        try check(try ExternalSubtitles(data: Data(ssa.utf8)).cues == assTrack.cues, "SSA legacy style alignment failed")
        for override in ["\\move(0,0,10,10)", "\\t(0,100,\\fs40)", "\\p1", "\\k20", "\\pos(nan,0)"] {
            let unsupported = ass.replacingOccurrences(of: "\\an9\\pos(480,72)", with: override)
            do { _ = try ExternalSubtitles(data: Data(unsupported.utf8)); try check(false, "Unsupported ASS semantics silently accepted") }
            catch is AppFailure { }
        }
        for setting in ["size:101%", "line:nan%", "position:-1%", "align:made-up", "align:start align:end", "region:missing"] {
            do { _ = try ExternalSubtitles(data: Data("WEBVTT\n\n00:01.000 --> 00:02.000 \(setting)\nInvalid\n".utf8)); try check(false, "Malformed WebVTT positioning accepted") }
            catch is AppFailure { }
        }
        for value in ["", "WEBVTT\n\nSTYLE\n::cue { color:red }", "1\n00:00:08,000 --> 00:00:02,000\nbad", "1\n00:00:1e1 --> 00:00:20,000\nbad", "1\n00:60:00,000 --> 01:01:00,000\nbad", "1\n00:00:01,000 --> 00:00:02,000\nbad\u{0}"] {
            do { _ = try ExternalSubtitles(data: Data(value.utf8)); try check(false, "Accepted malformed subtitle") }
            catch is AppFailure { }
        }
        do { _ = try ExternalSubtitles(data: Data(repeating: 65, count: ExternalSubtitles.maximumBytes + 1)); try check(false, "Accepted oversized subtitle") }
        catch is AppFailure { }
        for tooLarge in ["1\n00:00:01,000 --> 00:00:02,000\n" + String(repeating: "a", count: 16_385),
                         String(repeating: "00:01.000 --> 00:02.000\nCue\n\n", count: 50_001)] {
            do { _ = try ExternalSubtitles(data: Data(tooLarge.utf8)); try check(false, "Accepted too many or oversized cues") }
            catch is AppFailure { }
        }
        for range in [(Double.nan, 12.0, 16.0), (6.0, 5.0, 16.0), (6.0, 12.0, Double.infinity)] {
            do { _ = try subtitles.segment(start: range.0, end: range.1, mediaTimestamp: range.2); try check(false, "Accepted invalid segment clocks") }
            catch is AppFailure { }
        }
        print("PASS SRT/WebVTT/ASS/SSA parsing, preserved positions, crossing cues, seek clocks and malformed/effect bounds")
        guard CommandLine.arguments.count > 1 else { return }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        environment.removeValue(forKey: "AIRTHROW_PREPARATION_MODE")
        let prefs = PreparationPreferences(maximumBytes: 32 * 1024 * 1024, windowSeconds: 12)
        let source = ResolvedSource(url: directory.appendingPathComponent("video.mp4"), delivery: .file)
            .withExternalSubtitles(subtitles)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let media = try await MediaPreparer(environment: environment, preferences: prefs).prepare(source)
        try check(media.usesBoundedCache && media.playbackPath == .remux, "External captions forced full preparation or video encoding")
        let (manifest, _) = try await session.data(from: media.url)
        try check(String(decoding: manifest, as: UTF8.self).contains("external.m3u8"), "External rendition missing")
        let root = media.url.deletingLastPathComponent()
        let (trackManifest, _) = try await session.data(from: root.appendingPathComponent("external.m3u8"))
        let names = String(decoding: trackManifest, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("external-segment") }
        try check(names.count > 1, "Fixture did not span subtitle segments")
        let (cueData, response) = try await session.data(from: root.appendingPathComponent(String(names[1])))
        try check((response as? HTTPURLResponse)?.statusCode == 200 && String(decoding: cueData, as: UTF8.self).contains("Across a boundary"), "Distant subtitle segment did not retain its crossing cue")
        let (_, privateResponse) = try await session.data(from: root.appendingPathComponent("external.vtt"))
        try check((privateResponse as? HTTPURLResponse)?.statusCode == 404, "Private subtitle input became an HTTP route")
        let asset = AVURLAsset(url: media.url)
        let playable = try await asset.load(.isPlayable)
        try check(playable, "Native external subtitle HLS was unplayable")
        let group = try await asset.loadMediaSelectionGroup(for: .legible)
        try check(group?.options.isEmpty == false, "AVFoundation did not expose external captions")
        media.stop(); await media.waitForProducer()
        print("PASS default incremental external rendition, distant segment and native selectable captions")
        let complete = try await MediaPreparer(environment: environment, preferences: prefs).prepare(source, mode: .completeFile)
        try check(complete.readyRanges?.contains { $0.contains(3) } == true, "Complete subtitle HLS did not publish its ready seek range")
        let completeAsset = AVURLAsset(url: complete.url)
        let completeGroup = try await completeAsset.loadMediaSelectionGroup(for: .legible)
        try check(completeGroup?.options.isEmpty == false, "Complete-file preparation dropped external captions")
        complete.stop(); await complete.waitForProducer()
        print("PASS complete-file external subtitle compatibility")
        let retainedPreparer = MediaPreparer(environment: environment,
            preferences: PreparationPreferences(maximumBytes: 32 * 1024 * 1024, retainAll: true))
        do {
            let unexpected = try await retainedPreparer.prepare(source)
            unexpected.stop(); await unexpected.waitForProducer()
            try check(false, "Keep all output silently enabled complete-file preparation")
        } catch let failure as AppFailure {
            try check(failure.code == .unsupportedOperation && failure.message.contains("explicitly selected"),
                      "Retained external subtitles lost the explicit-backup explanation")
        }
        let retainedBackup = try await retainedPreparer.prepare(source, mode: .completeFile)
        let retainedGroup = try await AVURLAsset(url: retainedBackup.url).loadMediaSelectionGroup(for: .legible)
        try check(retainedGroup?.options.isEmpty == false, "Explicit retained subtitle backup lost native captions")
        retainedBackup.stop(); await retainedBackup.waitForProducer()
        print("PASS retained external captions require explicit full backup and remain natively selectable")
        let embedded = try await MediaPreparer(environment: environment, preferences: prefs)
            .prepare(ResolvedSource(url: directory.appendingPathComponent("embedded.mkv"), needsPreparation: true))
        try check(embedded.usesBoundedCache, "Indexed Matroska captions still required experimental opt-in")
        embedded.stop(); await embedded.waitForProducer()
        let server = try await MediaHTTPServer.start(file: directory.appendingPathComponent("embedded.mkv"), host: "127.0.0.1")
        let remote = try await MediaPreparer(environment: environment, preferences: prefs)
            .prepare(ResolvedSource(url: server.url!, needsPreparation: true))
        try check(remote.usesBoundedCache, "Remote indexed captions fell back to complete-file preparation")
        remote.stop(); await remote.waitForProducer(); server.stop()
        print("PASS default incremental local and remote indexed Matroska captions")

        let remoteServer = try await MediaHTTPServer.start(file: directory.appendingPathComponent("video.mp4"), host: "127.0.0.1")
        defer { remoteServer.stop() }
        let remoteFile = ResolvedSource(url: remoteServer.url!, delivery: .file).withExternalSubtitles(positioned)
        let remoteCaptions = try await MediaPreparer(environment: environment, preferences: prefs).prepare(remoteFile)
        try check(remoteCaptions.usesBoundedCache, "Finite remote captions forced complete preparation")
        let (remoteText, remoteResponse) = try await session.data(from: remoteCaptions.url.deletingLastPathComponent().appendingPathComponent("external-segment000001.vtt"))
        try check((remoteResponse as? HTTPURLResponse)?.statusCode == 200 && String(decoding: remoteText, as: UTF8.self).contains("position:30%,line-left"), "Remote seek lost caption positioning")
        remoteCaptions.stop(); await remoteCaptions.waitForProducer()
        let embeddedSource = ResolvedSource(url: directory.appendingPathComponent("embedded.mkv"), needsPreparation: true, conversionPolicy: .allowVideo)
            .withExternalSubtitles(positioned)
        var combinations: [(String, VideoUpscaler, CleanupNoiseReduction)] = [("FFmpeg", .lanczos, .ffmpeg)]
        if !CommandLine.arguments.contains("--software-only") {
            if #available(macOS 26, *), MTLCreateSystemDefaultDevice() != nil {
                combinations.append(("native GPU", .lanczos, .gpu))
                if environment["CI_SCALER_READY"] == "false" {
                    print("SKIP AI captions: independent VideoToolbox frame probe unavailable")
                } else if let reason = SuperResolutionSupport.unavailableReason(.lowLatency) {
                    print("SKIP AI Low Latency: \(reason)")
                } else {
                    combinations.append(("AI Low Latency", .lowLatency, .gpu))
                }
            } else { print("SKIP GPU and AI captions: macOS 26 and Metal required") }
        }
        if CommandLine.arguments.contains("--quick") { combinations.removeAll() }
        for (label, backend, noise) in combinations {
            print("CHECK \(label) preparing 1080p with embedded and external captions")
            let prepared = try await MediaPreparer(environment: environment,
                preferences: PreparationPreferences(maximumBytes: 512 * 1024 * 1024, windowSeconds: 12, noiseReduction: noise))
                .prepare(embeddedSource.withEnhancement(backend.isAI ? .upscale1080 : .cleanup1080, upscaler: backend))
            print("CHECK \(label) validating caption playlists, segments and native selection")
            try check(prepared.usesBoundedCache, "\(label) captions triggered complete preparation")
            let root = prepared.url.deletingLastPathComponent()
            let (master, _) = try await session.data(from: prepared.url)
            let masterText = String(decoding: master, as: UTF8.self)
            try check(masterText.contains("subtitle0.m3u8") && masterText.contains("external.m3u8"), "\(label) dropped an embedded/external subtitle track")
            for (prefix, expected) in [("subtitle0", "Across a boundary"), ("external", "position:30%,line-left")] {
                let (data, response) = try await session.data(from: root.appendingPathComponent("\(prefix)-segment000001.vtt"))
                try check((response as? HTTPURLResponse)?.statusCode == 200 && String(decoding: data, as: UTF8.self).contains(expected), "\(label) lost crossing cues/settings on a distant chunk")
            }
            let group = try await AVURLAsset(url: prepared.url).loadMediaSelectionGroup(for: .legible)
            try check(group?.options.count == 2, "\(label) did not expose both native subtitle tracks")
            if label != "FFmpeg" { try check(prepared.nativeProcessingDiagnostics?.frames ?? 0 > 0, "Native processing did not actually run") }
            prepared.stop(); await prepared.waitForProducer()
            print("PASS \(label) enhancement keeps embedded/external native renditions and seek positions")
        }
        print("CHECK complete-file subtitle positioning")
        let completePositioned = try await MediaPreparer(environment: environment, preferences: prefs).prepare(source.withExternalSubtitles(positioned), mode: .completeFile)
        let (completeText, _) = try await session.data(from: completePositioned.url.deletingLastPathComponent().appendingPathComponent("external-segment000000.vtt"))
        try check(String(decoding: completeText, as: UTF8.self).contains("position:30%,line-left"), "Complete backup stripped external position settings")
        completePositioned.stop(); await completePositioned.waitForProducer()
        do {
            let unsupported = try await MediaPreparer(environment: environment, preferences: prefs)
                .prepare(ResolvedSource(url: directory.appendingPathComponent("embedded.mp4"), needsPreparation: true))
            unsupported.stop(); await unsupported.waitForProducer()
            try check(false, "Non-indexed subtitles silently triggered full preparation")
        } catch let failure as AppFailure { try check(failure.code == .unsupportedOperation, "Non-indexed subtitle rejection changed") }
        print("PASS finite remote file captions, explicit complete layout and unsupported-index rejection")
        if CommandLine.arguments.contains("--delivery-only") { return }
        let defaultsName = "AirThrow.ExternalSubtitleChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let player = AVPlayer(); player.volume = 0
        let preparationEnvironment = environment
        let controller = PlaybackController(player: player, showReceiverWaitingScreen: false,
            resolveSource: { ResolvedSource(url: $0, delivery: .file) },
            historyStore: MediaHistoryStore(defaults: nil), allowVideoConversion: false, preferQuality: false,
            playbackDefaults: defaults,
            xtreamCatalogStore: XtreamCatalogStore(directory: directory.appendingPathComponent("catalogs")),
            xtreamCatalogDefaults: defaults,
            prepareSource: { try await MediaPreparer(environment: preparationEnvironment, preferences: prefs).prepare($0) },
            afterPlaybackBehavior: { .keepConnected }, integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        controller.setLocalDebugPlayback(true, showWindow: false)
        try controller.load(directory.appendingPathComponent("video.mp4").path)
        try await waitUntil { controller.canAddExternalSubtitles }
        var picker = SubtitlePickerRequest()
        picker.begin(controller: controller) {}
        try check(picker.takeReadySession(controller: controller) == controller.subtitleImportSessionID
                    && picker.consumeDismissal() && !picker.consumeDismissal(),
                  "An already-ready picker lost its one-time dismissal after presenting")
        _ = await player.seek(to: CMTime(seconds: 3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try controller.play()
        try await Task.sleep(for: .milliseconds(200))
        var draftApplications = 0
        let beforeDraft = controller.subtitleImportSessionID
        try picker.begin(controller: controller) {
            draftApplications += 1
            try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                             audioProcessing: .init(nightMode: true))
        }
        let afterDraft = controller.subtitleImportSessionID
        try check(afterDraft != beforeDraft && picker.takeReadySession(controller: controller) == nil && picker.isPending,
                  "Subtitle picker opened before the draft reload was ready")
        try check(picker.consumeDismissal() && !picker.consumeDismissal() && draftApplications == 1,
                  "Closing for the subtitle picker applied the draft twice")
        try await waitUntil { controller.canAddExternalSubtitles }
        let addSession = picker.takeReadySession(controller: controller)
        try check(addSession == afterDraft && !picker.isPending && picker.takeReadySession(controller: controller) == nil,
                  "Subtitle picker did not consume the final draft session exactly once")
        try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"), forSession: addSession)
        try await waitUntil { controller.snapshot.subtitleOptions?.count ?? 0 > 1 && player.rate > 0 }
        try check(controller.audioProcessing.nightMode, "Adding subtitles discarded the pending Night mode draft")
        try check(controller.player === player && player.currentTime().seconds >= 3 && player.currentTime().seconds < 8,
                  "Adding captions lost player identity, position or Play intent")
        let externalOption = controller.snapshot.subtitleOptions?.first { $0.label == "captions" }
        try check(externalOption != nil && controller.snapshot.selectedSubtitleID == externalOption?.id,
                  "Adding external captions left the track unselected")
        let off = controller.snapshot.subtitleOptions!.first { $0.label == "Off" }!
        try controller.selectSubtitle(off.id)
        try controller.selectSubtitle(externalOption!.id)
        controller.pause()
        try controller.selectSource("automatic")
        try await waitUntil { controller.snapshot.subtitleOptions?.contains { $0.label == "captions" && $0.id == controller.snapshot.selectedSubtitleID } == true }
        try check(player.rate == 0, "Source reload lost paused intent with an external track")
        try await controller.setExternalSubtitles(nil)
        try await waitUntil { controller.canAddExternalSubtitles && controller.snapshot.state != .loading }
        try check(controller.externalSubtitles == nil && player.rate == 0 && player.currentTime().seconds >= 3,
                  "Removing captions lost position or paused intent")
        try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"))
        try await waitUntil { controller.snapshot.subtitleOptions?.count ?? 0 > 1 }
        controller.pause()
        try picker.begin(controller: controller) {
            try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                             audioProcessing: .init(delaySeconds: 0.1, nightMode: true))
        }
        _ = picker.consumeDismissal()
        try check(picker.takeReadySession(controller: controller) == nil && picker.isPending,
                  "Replace Subtitles opened during the audio draft reload")
        do { try await waitUntil { (controller.canAddExternalSubtitles && controller.snapshot.state != .loading) || controller.snapshot.state == .failed } }
        catch {
            print("Synthetic DSP/caption state=\(controller.snapshot.state.rawValue) duration=\(controller.snapshot.duration ?? -1) item=\(player.currentItem?.status.rawValue ?? -1) error=\((player.currentItem?.error as NSError?)?.code ?? 0)")
            throw error
        }
        try check(controller.snapshot.state != .failed, "Audio/subtitle replacement failed: \(controller.snapshot.errorReason?.rawValue ?? "unknown")")
        try check(controller.audioProcessing.isActive && player.rate == 0 && player.currentTime().seconds >= 3,
                  "Audio adjustment lost the source position or paused intent")
        let replaceSession = picker.takeReadySession(controller: controller)
        try check(replaceSession == controller.subtitleImportSessionID, "Replace picker lost the reloaded session")
        try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"), forSession: replaceSession)
        try await waitUntil { controller.canAddExternalSubtitles }
        try check(controller.audioProcessing.nightMode && player.rate == 0 && player.currentTime().seconds >= 3,
                  "Replacing subtitles discarded draft options, position or Pause")
        try picker.begin(controller: controller) {
            try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                             audioProcessing: .init(nightMode: true))
        }
        _ = picker.consumeDismissal()
        let importSession = controller.subtitleImportSessionID
        try controller.load(directory.appendingPathComponent("video.mp4").path)
        try check(controller.externalSubtitles == nil && !controller.audioProcessing.isActive,
                  "A new video retained old per-video adjustments")
        try check(picker.takeReadySession(controller: controller) == nil && !picker.isPending,
                  "Source replacement retained a waiting subtitle picker")
        try await waitUntil { controller.canAddExternalSubtitles }
        let replacementItem = player.currentItem
        do {
            try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"), forSession: importSession)
            try check(false, "Stale subtitle picker attached captions to replacement video")
        } catch let failure as AppFailure {
            try check(failure.code == .invalidRequest && controller.externalSubtitles == nil && player.currentItem === replacementItem,
                      "Stale subtitle picker disturbed replacement playback")
        }
        try picker.begin(controller: controller) {
            try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                             audioProcessing: .init(nightMode: true))
        }
        _ = picker.consumeDismissal()
        picker.cancel()
        try await waitUntil { controller.canAddExternalSubtitles }
        try check(!picker.isPending && picker.takeReadySession(controller: controller) == nil && !picker.consumeDismissal(),
                  "Leaving or reopening Video options revived a cancelled subtitle picker after readiness")
        try picker.begin(controller: controller) {
            try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                             audioProcessing: .init())
        }
        _ = picker.consumeDismissal()
        controller.stop()
        try check(picker.takeReadySession(controller: controller) == nil && !picker.isPending,
                  "Stop retained a waiting subtitle picker")
        try controller.load(remoteServer.url!.absoluteString)
        try await waitUntil { controller.canAddExternalSubtitles }
        try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"))
        try await waitUntil { controller.snapshot.subtitleOptions?.count ?? 0 > 1 }
        try check(controller.externalSubtitles != nil, "Controller rejected a supported finite remote file")
        await controller.shutdownAndWait()
        print("PASS controller add/remove, persistent player, resume/paused intent and replacement reset (headless)")
    }
}
