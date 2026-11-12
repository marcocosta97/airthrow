import Foundation
import AVFoundation
@testable import AirThrowCore

@main @MainActor
struct CombinedMediaOptionsChecks {
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw NSError(domain: "CombinedMediaOptionsChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func resource(_ session: URLSession, _ base: URL, _ name: String) async throws -> Data {
        let (data, response) = try await session.data(from: base.appendingPathComponent(name))
        try check((response as? HTTPURLResponse)?.statusCode == 200, "Combined resource unavailable: \(name)")
        return data
    }
    static func settled(_ controller: PlaybackController) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            controller.refresh()
            if controller.snapshot.state == .failed { throw NSError(domain: "CombinedController", code: 1) }
            if controller.snapshot.state == .awaitingReceiver { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try check(false, "Combined controller did not settle")
    }
    static func main() async {
        do { try await run() } catch { print("FAIL combined media options:", error); exit(1) }
    }
    static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let fixture = directory.appendingPathComponent("bitmap.mkv")
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        environment.removeValue(forKey: "AIRTHROW_PREPARATION_MODE")
        let preferences = PreparationPreferences(maximumBytes: 64 * 1024 * 1024, windowSeconds: 12, audioMode: .lossless)
        let text = try ExternalSubtitles(data: Data("WEBVTT\n\n00:02.000 --> 00:22.000 align:start\nExternal combined caption\n".utf8))
        let original = ResolvedSource(url: fixture, needsPreparation: true, delivery: .file)
            .withImageSubtitleRecognition(true).withExternalSubtitles(text)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for (label, processing) in [("original", AudioProcessingOptions()),
                                    ("binaural", .init(delaySeconds: 0.15, nightMode: true, binaural: true))] {
            let prepared = try await MediaPreparer(environment: environment, preferences: preferences)
                .prepare(original.withAudioProcessing(processing))
            do {
                try check(prepared.usesBoundedCache, "Combined features forced complete preparation")
                try check(prepared.playbackPath == (processing.binaural ? .audioConversion : .remux), "Combined playback path is inaccurate")
                let base = prepared.url.deletingLastPathComponent()
                let (master, _) = try await session.data(from: prepared.url)
                let masterText = String(decoding: master, as: UTF8.self)
                try check(masterText.contains("(OCR)") && masterText.contains("external.m3u8"), "Combined tracks missing")
                try check(processing.binaural ? !masterText.contains("audio-flac-") : masterText.contains("audio-flac-6"), "Binaural/lossless selection conflict")
                let crossing = try await resource(session, base, "subtitle0-segment000001.vtt")
                try check(String(decoding: crossing, as: UTF8.self).contains("Across the boundary"), "Combined OCR lost a crossing caption")
                let external = try await resource(session, base, "external-segment000001.vtt")
                try check(String(decoding: external, as: UTF8.self).contains("External combined caption"), "Combined external captions missing")
                let distant = try await resource(session, base, "subtitle0-segment000003.vtt")
                try check(String(decoding: distant, as: UTF8.self).contains("could not be recognized"), "Unreadable future subtitle interrupted or disappeared")
                let asset = AVURLAsset(url: prepared.url)
                let playable = try await asset.load(.isPlayable)
                try check(playable, "Combined HLS is not playable")
                let audio = try await asset.loadMediaSelectionGroup(for: .audible)
                let captions = try await asset.loadMediaSelectionGroup(for: .legible)
                try check(captions?.options.count == 2, "Combined native text/OCR choices missing")
                try check(processing.binaural ? audio?.options.count == 1 : (audio?.options.count ?? 0) >= 2,
                          "Combined native AAC/FLAC choices incorrect")
                if processing.binaural {
                    let playlist = try await resource(session, base, "stream_0.m3u8")
                    try playlist.write(to: directory.appendingPathComponent("combined-video.m3u8"))
                    for index in [3, 0, 2, 1] {
                        let audioInit = try await resource(session, base, String(format: "audio0-init%06d.mp4", index))
                        let audioData = try await resource(session, base, String(format: "audio0-segment%06d.m4s", index))
                        try (audioInit + audioData).write(to: directory.appendingPathComponent("combined-audio-\(index).mp4"))
                        let videoInit = try await resource(session, base, String(format: "init%06d.mp4", index))
                        let videoData = try await resource(session, base, String(format: "segment%06d.m4s", index))
                        try (videoInit + videoData).write(to: directory.appendingPathComponent("combined-video-\(index).mp4"))
                    }
                }
                prepared.stop(); await prepared.waitForProducer()
                print("PASS", label, "with OCR + external captions, distant requests, native track choices and bounded delivery")
            } catch { prepared.stop(); await prepared.waitForProducer(); throw error }
        }
        let suite = "AirThrow.CombinedOptionsChecks." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let playbackEnvironment = environment
        let controller = PlaybackController(networkLibrary: NetworkLibraryModel(directory: directory.appendingPathComponent("shares")),
            showReceiverWaitingScreen: false,
            resolveSource: { ResolvedSource(url: $0, needsPreparation: true, delivery: .file) },
            historyStore: MediaHistoryStore(defaults: nil), videoPlaylistStore: VideoPlaylistStore(defaults: nil),
            playbackDefaults: defaults, xtreamCatalogStore: XtreamCatalogStore(directory: directory.appendingPathComponent("catalogs")),
            xtreamCatalogDefaults: defaults,
            prepareSource: { try await MediaPreparer(environment: playbackEnvironment, preferences: preferences).prepare($0) },
            afterPlaybackBehavior: { .keepConnected }, integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        try controller.load(fixture.path, autoplay: false)
        try await settled(controller)
        let player = controller.player
        try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false,
            audioProcessing: .init(delaySeconds: 0.15, nightMode: true, binaural: true), recognizeImageSubtitles: true)
        try await settled(controller)
        try check(controller.recognizeImageSubtitles && controller.audioProcessing.binaural && player === controller.player && player.rate == 0,
                  "Combined choices replaced the shared player or paused intent")
        let externalFile = directory.appendingPathComponent("external.vtt")
        try text.webVTT.write(to: externalFile)
        try await controller.setExternalSubtitles(externalFile)
        try await settled(controller)
        try check(controller.recognizeImageSubtitles && controller.audioProcessing.binaural && controller.externalSubtitles != nil,
                  "Subtitle replacement reset combined choices")
        controller.stop()
        try check(!controller.recognizeImageSubtitles && !controller.audioProcessing.isActive && controller.externalSubtitles == nil,
                  "Stop leaked per-video choices")
        print("PASS combined controller reload, external-caption replacement, persistent player, paused intent and Stop reset")
    }
}
