import Foundation
import AVFoundation
@testable import AirThrowCore

@main @MainActor struct DirectFLACChecks {
    static func check(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "DirectFLACChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() async {
        do { try await run() } catch { print("FAIL", error); exit(1) }
    }
    static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let source = ResolvedSource(url: directory.appendingPathComponent(CommandLine.arguments[2]), needsPreparation: true)
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let prefs = PreparationPreferences(maximumBytes: 8 * 1024 * 1024, windowSeconds: 12)
        let preparer = MediaPreparer(environment: environment, preferences: prefs)
        let started = ContinuousClock.now
        if CommandLine.arguments.last == "--reject" {
            do {
                let result = try await preparer.prepare(source)
                result.stop()
                try check(false, "Ambiguous source grid was accepted")
            } catch let error as AppFailure {
                try check(error.message.contains("compatibility backup"), "Unexpected clock rejection")
                print("PASS unsupported FLAC grid requests explicit backup")
                return
            }
        }
        let media = try await preparer.prepare(source)
        defer { media.stop() }
        try check(media.playbackPath == .remux, "Original FLAC reported as audio conversion")
        try check(media.usesBoundedCache && media.url.pathExtension == "m3u8", "FLAC started whole-file processing")
        try check((media.readyRanges?.last?.end ?? 100) < 20, "Startup prepared the whole fixture")
        try check(started.duration(to: .now) < .seconds(20), "Startup exceeded bounded deadline")
        print("PASS bounded default FLAC remux startup", started.duration(to: .now).timeInterval)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let root = media.url.deletingLastPathComponent()
        let (data, _) = try await session.data(from: media.url)
        let master = String(decoding: data, as: UTF8.self)
        try check(master.contains("audio-flac-") && master.contains("audio-aac-2"), "FLAC and AAC codec groups are missing")
        let (playlist, _) = try await session.data(from: root.appendingPathComponent("stream_0.m3u8"))
        try playlist.write(to: directory.appendingPathComponent("video-playlist.m3u8"))
        for index in [3, 0, 1, 2, 3] {
            for prefix in ["audio1", "audio0"] {
                let (initialization, ir) = try await session.data(from: root.appendingPathComponent(String(format: "\(prefix)-init%06d.mp4", index)))
                let (segment, sr) = try await session.data(from: root.appendingPathComponent(String(format: "\(prefix)-segment%06d.m4s", index)))
                try check((ir as? HTTPURLResponse)?.statusCode == 200 && (sr as? HTTPURLResponse)?.statusCode == 200, "Out-of-order audio fetch failed")
                let output = directory.appendingPathComponent("\(prefix)-\(index).mp4")
                if index == 3, FileManager.default.fileExists(atPath: output.path) {
                    try check(try Data(contentsOf: output) == initialization + segment, "Regenerated FLAC/AAC fragment changed")
                }
                try (initialization + segment).write(to: output)
            }
        }
        let player = AVPlayer(url: media.url)
        player.volume = 0
        let deadline = ContinuousClock.now + .seconds(15)
        while player.currentItem?.status == .unknown && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try check(player.currentItem?.status == .readyToPlay, "Native FLAC HLS readiness failed")
        if let item = player.currentItem, let group = try await item.asset.loadMediaSelectionGroup(for: .audible) {
            try check(group.options.count == 2, "Native FLAC/AAC alternatives missing")
            for option in group.options {
                item.select(option, in: group)
                try check(item.currentMediaSelection.selectedMediaOption(in: group) == option, "Native audio selection failed")
            }
        } else { try check(false, "Native audio alternatives missing") }
        player.replaceCurrentItem(with: nil)
        media.stop()
        await media.waitForProducer()
        let backup = try await MediaPreparer(environment: environment, preferences: .init(maximumBytes: 32 * 1024 * 1024))
            .prepare(source, mode: .completeFile)
        let (complete, _) = try await session.data(from: backup.url)
        try complete.write(to: directory.appendingPathComponent("backup.mp4"))
        try check(backup.playbackPath == .remux && !backup.usesBoundedCache, "Explicit backup did not preserve FLAC")
        backup.stop()
        let native = try await SourceResolver(environment: environment).resolve(directory.appendingPathComponent("backup.mp4"))
        try check(native.playbackPath == .direct && !native.needsPreparation, "Native MP4 forced preparation")
        let direct = try await preparer.prepare(native)
        try check(direct.playbackPath == .direct, "Native MP4 FLAC was reprocessed")
        direct.stop()
        print("PASS codec-separated native FLAC/AAC selection, out-of-order regeneration, explicit backup and native MP4 direct")
    }
}
