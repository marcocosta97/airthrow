import Foundation
import AVFoundation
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
        for value in ["", "WEBVTT\n\nSTYLE\n::cue { color:red }", "1\n00:00:08,000 --> 00:00:02,000\nbad", "1\n00:00:1e1 --> 00:00:20,000\nbad", "1\n00:60:00,000 --> 01:01:00,000\nbad", "1\n00:00:01,000 --> 00:00:02,000\nbad\u{0}"] {
            do { _ = try ExternalSubtitles(data: Data(value.utf8)); try check(false, "Accepted malformed subtitle") }
            catch is AppFailure { }
        }
        do { _ = try ExternalSubtitles(data: Data(repeating: 65, count: ExternalSubtitles.maximumBytes + 1)); try check(false, "Accepted oversized subtitle") }
        catch is AppFailure { }
        print("PASS SRT/WebVTT parsing, bounded inputs, crossing cues, seek clocks and malformed data")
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
        let completeAsset = AVURLAsset(url: complete.url)
        let completeGroup = try await completeAsset.loadMediaSelectionGroup(for: .legible)
        try check(completeGroup?.options.isEmpty == false, "Complete-file preparation dropped external captions")
        complete.stop(); await complete.waitForProducer()
        print("PASS complete-file external subtitle compatibility")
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
        _ = await player.seek(to: CMTime(seconds: 3, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        try controller.play()
        try await Task.sleep(for: .milliseconds(200))
        try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"))
        try await waitUntil { controller.snapshot.subtitleOptions?.count ?? 0 > 1 && player.rate > 0 }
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
        try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
                                         audioProcessing: .init(delaySeconds: 0.1, nightMode: true))
        try await waitUntil { (controller.canAddExternalSubtitles && controller.snapshot.state != .loading) || controller.snapshot.state == .failed }
        try check(controller.snapshot.state != .failed, "Audio/subtitle replacement failed: \(controller.snapshot.errorReason?.rawValue ?? "unknown")")
        try check(controller.audioProcessing.isActive && player.rate == 0 && player.currentTime().seconds >= 3,
                  "Audio adjustment lost the source position or paused intent")
        let importSession = controller.subtitleImportSessionID
        try controller.load(directory.appendingPathComponent("video.mp4").path)
        try check(controller.externalSubtitles == nil && !controller.audioProcessing.isActive,
                  "A new video retained old per-video adjustments")
        try await waitUntil { controller.canAddExternalSubtitles }
        let replacementItem = player.currentItem
        do {
            try await controller.setExternalSubtitles(directory.appendingPathComponent("captions.srt"), forSession: importSession)
            try check(false, "Stale subtitle picker attached captions to replacement video")
        } catch let failure as AppFailure {
            try check(failure.code == .invalidRequest && controller.externalSubtitles == nil && player.currentItem === replacementItem,
                      "Stale subtitle picker disturbed replacement playback")
        }
        await controller.shutdownAndWait()
        print("PASS controller add/remove, persistent player, resume/paused intent and replacement reset (headless)")
    }
}
