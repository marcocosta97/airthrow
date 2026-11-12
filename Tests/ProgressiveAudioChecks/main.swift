import Foundation
import AVFoundation
@testable import AirThrowCore

@main @MainActor struct ProgressiveAudioChecks {
    static func check(_ yes: Bool, _ message: String) throws {
        if !yes { throw NSError(domain: "ProgressiveAudioChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() async {
        do { try await run() } catch { print("FAIL", error); exit(1) }
    }
    static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var environment = ProcessInfo.processInfo.environment; environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let prefs = PreparationPreferences(maximumBytes: 8 * 1024 * 1024, windowSeconds: 12, audioMode: .lossless)
        try check(prefs.remuxCache && !prefs.completeFile, "Default is not progressive")
        let source = ResolvedSource(url: directory.appendingPathComponent(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "source.mkv"), needsPreparation: true)
        let before = ContinuousClock.now
        if CommandLine.arguments.last == "--reject" {
            do {
                let unexpected = try await MediaPreparer(environment: environment, preferences: prefs).prepare(source)
                unexpected.stop()
                try check(false, "Ambiguous audio clock was accepted")
            } catch let failure as AppFailure {
                try check(failure.message.contains("compatibility backup"), "Unexpected failure for ambiguous audio clock")
                print("PASS ambiguous audio clock requests explicit complete-file backup before publishing")
                return
            }
        }
        let media = try await MediaPreparer(environment: environment, preferences: prefs).prepare(source)
        defer { media.stop() }
        try check(media.usesBoundedCache && media.url.pathExtension == "m3u8", "Lossless forced whole-file preparation")
        try check(media.readyRanges?.last?.end ?? 100 < 20, "Startup prepared the whole video")
        print("PASS startup seconds", before.duration(to: .now).timeInterval)
        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: media.url)
        let master = String(decoding: data, as: UTF8.self)
        try check(master.contains("audio-flac-6") && master.contains("audio-aac-2"), "Audio codecs share one rendition group")
        let root = media.url.deletingLastPathComponent()
        let (videoPlaylist, _) = try await session.data(from: root.appendingPathComponent("stream_0.m3u8"))
        try videoPlaylist.write(to: directory.appendingPathComponent("video-playlist.m3u8"))
        for index in [3, 0, 1, 2] {
            for prefix in ["audio1", "audio0"] {
                let (initialization, ir) = try await session.data(from: root.appendingPathComponent(String(format: "\(prefix)-init%06d.mp4", index)))
                let (segment, sr) = try await session.data(from: root.appendingPathComponent(String(format: "\(prefix)-segment%06d.m4s", index)))
                try check((ir as? HTTPURLResponse)?.statusCode == 200 && (sr as? HTTPURLResponse)?.statusCode == 200, "Audio segment not available")
                try (initialization + segment).write(to: directory.appendingPathComponent("\(prefix)-\(index).mp4"))
            }
        }
        let player = AVPlayer(url: media.url); player.volume = 0
        let deadline = Date().addingTimeInterval(15)
        while player.currentItem?.status == .unknown && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try check(player.currentItem?.status == .readyToPlay, "Native FLAC HLS not ready")
        if let item = player.currentItem, let group = try await item.asset.loadMediaSelectionGroup(for: .audible) {
            try check(group.options.count >= 2, "Missing native FLAC/AAC alternatives")
        } else { try check(false, "Missing native audio group") }
        player.replaceCurrentItem(with: nil)
        print("PASS progressive FLAC/AAC grouping, out-of-order segments and native readiness")
        if CommandLine.arguments.count == 2 {
            let text = try ExternalSubtitles(data: Data("WEBVTT\n\n00:01.000 --> 00:22.000 line:10% align:start\nProgressive caption\n".utf8))
            for (name, delay) in [("delay", 0.25), ("advance", -0.25)] {
                let adjusted = try await MediaPreparer(environment: environment, preferences: prefs)
                    .prepare(source.withExternalSubtitles(text).withAudioProcessing(.init(delaySeconds: delay)))
                do {
                    try check(adjusted.usesBoundedCache, "Audio delay forced whole-file preparation")
                    let base = adjusted.url.deletingLastPathComponent()
                    for index in 0..<4 {
                        let (initialization, _) = try await session.data(from: base.appendingPathComponent(String(format: "audio1-init%06d.mp4", index)))
                        let (segment, _) = try await session.data(from: base.appendingPathComponent(String(format: "audio1-segment%06d.m4s", index)))
                        try (initialization + segment).write(to: directory.appendingPathComponent("\(name)-\(index).mp4"))
                    }
                    let (captions, _) = try await session.data(from: base.appendingPathComponent("external-segment000003.vtt"))
                    try check(String(decoding: captions, as: UTF8.self).contains("line:10%"), "Progressive audio dropped caption settings")
                    adjusted.stop()
                } catch { adjusted.stop(); throw error }
            }
            print("PASS progressive signed delay and positioned caption sidecars")
        }

    }
}
