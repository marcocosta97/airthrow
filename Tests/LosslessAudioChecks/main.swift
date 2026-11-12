import Foundation
import AVFoundation
import AudioToolbox
import AirThrowCore

@main
struct LosslessAudioChecks {
    static func check(_ value: Bool, _ message: String) throws {
        guard value else { throw NSError(domain: "LosslessAudioChecks", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    @MainActor static func main() async {
        do { try await run() }
        catch { print("FAIL lossless audio checks: \(error)"); exit(1) }
    }

    @MainActor static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let suite = "AirThrow-LosslessChecks-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try check(PreparationPreferences.current(defaults).audioMode == .compatible, "Default audio mode changed")
        defaults.set(PreparedAudioMode.lossless.rawValue, forKey: PreparationPreferences.audioModeKey)
        try check(PreparationPreferences.current(defaults).audioMode == .lossless, "Lossless preference not restored")
        defaults.set("invalid", forKey: PreparationPreferences.audioModeKey)
        try check(PreparationPreferences.current(defaults).audioMode == .compatible, "Invalid preference did not fail safe")
        let preparer = MediaPreparer(preferences: PreparationPreferences(audioMode: .lossless))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for name in ["truehd", "flac", "dts"] {
            let source = ResolvedSource(url: directory.appendingPathComponent(name + ".mkv"), needsPreparation: true)
            let prepared = try await preparer.prepare(source, mode: .completeFile)
            defer { prepared.stop() }
            try check(!prepared.usesBoundedCache && prepared.url.pathExtension == "mp4", "Lossless must use complete-file delivery")
            let (data, response) = try await session.data(from: prepared.url)
            try check((response as? HTTPURLResponse)?.statusCode == 200, "Missing prepared output")
            let file = directory.appendingPathComponent(name + "-lossless.mp4")
            try data.write(to: file)
            let asset = AVURLAsset(url: file)
            try check(try await asset.load(.isPlayable), "Native asset is not playable")
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try check(tracks.count == 2, "Lossless output must retain FLAC plus AAC fallback: \(name), found \(tracks.count)")
            let group = try await asset.loadMediaSelectionGroup(for: .audible)
            try check(group?.options.count == 2, "Audio alternatives are not natively selectable")
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            let deadline = ContinuousClock.now + .seconds(10)
            while item.status == .unknown && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try check(item.status == .readyToPlay, "Native player did not become ready")
            if let group {
                let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                try check(selected?.mediaSubTypes.contains(NSNumber(value: kAudioFormatFLAC)) == true,
                          "Lossless was not selected by default")
                for option in group.options {
                    item.select(option, in: group)
                    try check(item.currentMediaSelection.selectedMediaOption(in: group) == option,
                              "Native audio selection failed")
                }
            }
            player.replaceCurrentItem(with: nil)
            prepared.stop()
            print("PASS \(name): native complete-file readiness and selectable FLAC/AAC alternatives")
        }
        let source = ResolvedSource(url: directory.appendingPathComponent("flac.mkv"), needsPreparation: true)
        do {
            _ = try await preparer.prepare(source.withConversionPolicy(.allowVideo).withEnhancement(.upscale1080))
            try check(false, "Lossless silently accepted video processing")
        } catch let failure as AppFailure {
            try check(failure.code == .unsupportedOperation, "Unexpected unsupported combination error")
        }
        do {
            _ = try await preparer.prepare(source.withTransportRemux(isLive: true))
            try check(false, "Lossless silently accepted live video")
        } catch let failure as AppFailure {
            try check(failure.code == .unsupportedOperation, "Unexpected live restriction error")
        }
        let compatible = try await MediaPreparer().prepare(
            ResolvedSource(url: directory.appendingPathComponent("truehd.mkv"), needsPreparation: true), mode: .completeFile)
        let (compatibleData, _) = try await session.data(from: compatible.url)
        try compatibleData.write(to: directory.appendingPathComponent("compatible.mp4"))
        compatible.stop()
        print("PASS unsupported video processing/live rejected; preference defaults and persistence; default compatibility output")
    }
}
