#if SWIFT_PACKAGE
@testable import AirThrowCore
#endif
import Foundation
import AVFoundation

@main @MainActor
struct AudioProcessingChecks {
    static func check(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "AudioProcessingChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() async {
        do { try await run() }
        catch { print("FAIL audio processing: \(error)"); exit(1) }
    }
    static func run() async throws {
        try check(!AudioProcessingOptions().isActive, "Defaults changed playback")
        try check(AudioProcessingOptions(delaySeconds: .nan).delaySeconds == 0, "NaN delay")
        try check(AudioProcessingOptions(delaySeconds: .infinity).delaySeconds == 0, "Infinite delay")
        try check(AudioProcessingOptions(delaySeconds: 20).delaySeconds == 3, "Upper delay bound")
        try check(AudioProcessingOptions(delaySeconds: -20).delaySeconds == -3, "Lower delay bound")
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let preparer = MediaPreparer(environment: environment, preferences: .init())
        let source = ResolvedSource(url: directory.appendingPathComponent("input.mp4"), delivery: .file)
        for (name, options) in [("delay", AudioProcessingOptions(delaySeconds: 0.25)),
                                ("advance", AudioProcessingOptions(delaySeconds: -0.25)),
                                ("night", AudioProcessingOptions(nightMode: true))] {
            let adjusted = source.withAudioProcessing(options)
            try check(adjusted.needsPreparationPipeline && adjusted.playbackPath == .audioConversion, "DSP bypassed preparation")
            let prepared = try await preparer.prepare(adjusted, mode: .completeFile)
            do {
                try check(prepared.playbackPath == .audioConversion, "DSP copied compressed audio")
                try check(prepared.readyRanges?.contains(where: { $0.contains(3) }) == true,
                          "Complete prepared file has no ready seek range")
                let playable = try await AVURLAsset(url: prepared.url).load(.isPlayable)
                try check(playable, "Adjusted output not natively playable")
                let (bytes, _) = try await URLSession.shared.data(from: prepared.url)
                try bytes.write(to: directory.appendingPathComponent(name + ".mp4"))
                prepared.stop()
            } catch { prepared.stop(); throw error }
        }
        let captions = try ExternalSubtitles(data: Data("WEBVTT\n\n00:01.000 --> 00:03.000\nCombined fixture\n".utf8))
        let combined = source.withExternalSubtitles(captions).withAudioProcessing(.init(delaySeconds: 0.25, nightMode: true))
        let lossless = MediaPreparer(environment: environment, preferences: .init(audioMode: .lossless))
        let output = try await lossless.prepare(combined, mode: .completeFile)
        do {
            let (bytes, _) = try await URLSession.shared.data(from: output.url)
            let manifest = String(decoding: bytes, as: UTF8.self)
            try check(manifest.contains("GROUP-ID=\"lossless\"") && manifest.contains("GROUP-ID=\"stereo\""), "Backup mixed audio codec groups")
            let asset = AVURLAsset(url: output.url)
            let root = output.url.deletingLastPathComponent()
            for prefix in ["1", "2"] {
                let (initialization, _) = try await URLSession.shared.data(from: root.appendingPathComponent("init" + prefix + ".mp4"))
                let (playlist, _) = try await URLSession.shared.data(from: root.appendingPathComponent("stream_" + prefix + ".m3u8"))
                let segments = String(decoding: playlist, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") && !$0.isEmpty }
                var joined = initialization
                for segment in segments { let (data, _) = try await URLSession.shared.data(from: root.appendingPathComponent(String(segment))); joined += data }
                try joined.write(to: directory.appendingPathComponent("combined-audio" + prefix + ".mp4"))
            }
            let (captions, _) = try await URLSession.shared.data(from: root.appendingPathComponent("external-segment000000.vtt"))
            try check(String(decoding: captions, as: UTF8.self).contains("Combined fixture"), "Combined backup lost captions")
            let audio = try await asset.loadMediaSelectionGroup(for: .audible)
            let subtitles = try await asset.loadMediaSelectionGroup(for: .legible)
            try check(audio?.options.count == 2 && subtitles?.options.isEmpty == false, "Combined processing lost tracks: audio \(audio?.options.count ?? -1), subtitles \(subtitles?.options.count ?? -1)")
            output.stop()
        } catch { output.stop(); throw error }
        print("PASS combined lossless/stereo alternatives, external subtitles and signed audio DSP")
        do {
            _ = try await preparer.prepare(ResolvedSource(url: source.url, isLive: true).withAudioProcessing(.init(nightMode: true)))
            try check(false, "Live DSP was accepted")
        } catch let failure as AppFailure { try check(failure.code == .unsupportedOperation, "Wrong live failure") }
        print("PASS audio processing bounds, default isolation, finite readiness, live rejection")
    }
}
