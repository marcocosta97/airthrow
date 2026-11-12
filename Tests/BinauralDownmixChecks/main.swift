import Foundation
import AVFoundation
@testable import AirThrowCore

@main @MainActor struct BinauralDownmixChecks {
    static func check(_ yes: Bool, _ message: String) throws {
        if !yes { throw NSError(domain: "BinauralDownmixChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() async {
        do { try await run() } catch { print("FAIL binaural", error); exit(1) }
    }
    static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"]
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let prefs = PreparationPreferences(maximumBytes: 12 * 1024 * 1024, windowSeconds: 12, audioMode: .lossless)
        let preparer = MediaPreparer(environment: environment, preferences: prefs)
        try check(!AudioProcessingOptions().binaural && !AudioProcessingOptions().isActive, "Default changed")
        try check(AudioProcessingOptions(binaural: true).isActive, "Binaural bypassed preparation")
        for (layout, count) in [("stereo", 2), ("7.1(wide)", 8), ("5.1", 8), ("unknown", 6)] {
            do { _ = try BinauralDownmix.channels(layout: layout, count: count); try check(false, "Unsupported layout accepted") }
            catch let failure as AppFailure { try check(failure.code == .unsupportedOperation, "Wrong layout failure") }
        }
        try BinauralDownmix.writeResponses(in: directory)
        for (layout, count) in [("5.1", 6), ("5.1(side)", 6), ("7.1", 8)] {
            let graph = try BinauralDownmix.graph(after: ["anull"], layout: layout, count: count, directory: directory)
            try graph.write(to: directory.appendingPathComponent("graph-" + layout + ".txt"), atomically: true, encoding: .utf8)
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func download(_ url: URL) async throws -> Data {
            let (data, response) = try await session.data(from: url)
            try check((response as? HTTPURLResponse)?.statusCode == 200, "Missing prepared resource")
            return data
        }
        let longSource = ResolvedSource(url: directory.appendingPathComponent("long.mkv"), needsPreparation: true)
            .withAudioProcessing(.init(binaural: true))
        let longStart = ContinuousClock.now
        let longMedia = try await preparer.prepare(longSource)
        do {
            let elapsed = longStart.duration(to: .now).timeInterval
            try check(longMedia.usesBoundedCache && elapsed < 10, "Long input waited for full audio conversion")
            try check(longMedia.readyRanges?.last?.end ?? 100 < 20, "Long input filled whole movie")
            print("PASS 30-minute fixture bounded startup seconds", elapsed)
            longMedia.stop()
        } catch { longMedia.stop(); throw error }
        let captions = try ExternalSubtitles(data: Data("WEBVTT\n\n00:01.000 --> 00:23.000\nBinaural caption\n".utf8))
        for (name, file, options) in [
            ("binaural", "input.mkv", AudioProcessingOptions(binaural: true)),
            ("later-night", "input.mkv", AudioProcessingOptions(delaySeconds: 0.25, nightMode: true, binaural: true)),
            ("earlier-night", "input.mkv", AudioProcessingOptions(delaySeconds: -0.25, nightMode: true, binaural: true)),
            ("seven", "seven.mkv", AudioProcessingOptions(binaural: true)),
            ("side", "side.mkv", AudioProcessingOptions(binaural: true)),
            ("mixed", "mixed.mkv", AudioProcessingOptions(binaural: true)),
            ("rate441", "rate441.mkv", AudioProcessingOptions(binaural: true)),
            ("rate960", "rate960.mkv", AudioProcessingOptions(binaural: true))
        ] {
            let source = ResolvedSource(url: directory.appendingPathComponent(file), needsPreparation: true)
                .withAudioProcessing(options).withExternalSubtitles(captions)
            let complete = try await preparer.prepare(source, mode: .completeFile)
            do {
                try check(complete.playbackPath == .audioConversion, "Video was re-encoded")
                let master = String(decoding: try await download(complete.url), as: UTF8.self)
                try check(master.contains("SUBTITLES"), "Complete backup lost captions")
                let base = complete.url.deletingLastPathComponent()
                let list = String(decoding: try await download(base.appendingPathComponent("stream_0.m3u8")), as: UTF8.self)
                var joined = try await download(base.appendingPathComponent("init0.mp4"))
                for line in list.split(separator: "\n") where !line.hasPrefix("#") && !line.isEmpty {
                    joined += try await download(base.appendingPathComponent(String(line)))
                }
                try joined.write(to: directory.appendingPathComponent(name + "-complete.mp4"))
                let text = try await download(base.appendingPathComponent("external-segment000000.vtt"))
                try check(String(decoding: text, as: UTF8.self).contains("Binaural caption"), "Complete backup lost caption payload")
                complete.stop()
            } catch { complete.stop(); throw error }
            let before = ContinuousClock.now
            let progressive = try await preparer.prepare(source)
            do {
                let elapsed = before.duration(to: .now).timeInterval
                try check(progressive.usesBoundedCache, "Binaural waited for whole file")
                try check(progressive.readyRanges?.last?.end ?? 100 < 20, "Startup prepared whole video")
                try check(elapsed < 20, "Startup exceeded bound")
                print("PASS", name, "progressive startup seconds", elapsed)
                let master = String(decoding: try await download(progressive.url), as: UTF8.self)
                try check(master.contains("Binaural Headphones") && !master.contains("flac") && !master.contains("Lossless"), "Binaural misrepresented as original surround")
                let base = progressive.url.deletingLastPathComponent()
                let playlist = try await download(base.appendingPathComponent("stream_0.m3u8"))
                try playlist.write(to: directory.appendingPathComponent(name + "-playlist.m3u8"))
                let count = String(decoding: playlist, as: UTF8.self).components(separatedBy: "#EXTINF:").count - 1
                // Fetch out of order so a seek must reconstruct the FIR/compressor state.
                for index in Array((0..<count).reversed()) {
                    let initial = try await download(base.appendingPathComponent(String(format: "audio0-init%06d.mp4", index)))
                    let segment = try await download(base.appendingPathComponent(String(format: "audio0-segment%06d.m4s", index)))
                    try (initial + segment).write(to: directory.appendingPathComponent("\(name)-audio-\(index).mp4"))
                    let videoInitial = try await download(base.appendingPathComponent(String(format: "init%06d.mp4", index)))
                    let videoSegment = try await download(base.appendingPathComponent(String(format: "segment%06d.m4s", index)))
                    try (videoInitial + videoSegment).write(to: directory.appendingPathComponent("\(name)-video-\(index).mp4"))
                }
                let text = try await download(base.appendingPathComponent("external-segment000003.vtt"))
                try check(String(decoding: text, as: UTF8.self).contains("Binaural caption"), "Binaural lost captions")
                let player = AVPlayer(url: progressive.url); player.volume = 0
                let deadline = Date().addingTimeInterval(10)
                while player.currentItem?.status == .unknown && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
                try check(player.currentItem?.status == .readyToPlay, "Native player rejected binaural HLS")
                player.replaceCurrentItem(with: nil)
                progressive.stop()
            } catch { progressive.stop(); throw error }
        }
        let stereo = ResolvedSource(url: directory.appendingPathComponent("stereo.mp4"), delivery: .file)
        do {
            let result = try await preparer.prepare(stereo.withAudioProcessing(.init(binaural: true)))
            result.stop(); try check(false, "Stereo was silently panned")
        } catch let failure as AppFailure { try check(failure.message.contains("labelled 5.1"), "Wrong stereo failure") }
        environment["AIRTHROW_FFMPEG"] = directory.appendingPathComponent("missing-filters").path
        do {
            let result = try await MediaPreparer(environment: environment, preferences: prefs).prepare(
                ResolvedSource(url: directory.appendingPathComponent("input.mkv"), needsPreparation: true).withAudioProcessing(.init(binaural: true)))
            result.stop(); try check(false, "Missing filter accepted")
        } catch let failure as AppFailure { try check(failure.message.contains("lacks the filters"), "Missing filter failed unclearly") }
        let direct = try await preparer.prepare(stereo)
        try check(direct.playbackPath == .direct, "Default direct file changed")
        direct.stop()
        print("PASS binaural defaults, exact supported layouts, missing-filter rejection, copied video path, native readiness and captions")
    }
}
