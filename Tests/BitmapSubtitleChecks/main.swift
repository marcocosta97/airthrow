import Foundation
import AVFoundation
import CoreGraphics
import CoreText
@testable import AirThrowCore

@main @MainActor struct BitmapSubtitleChecks {
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try value() else { throw NSError(domain: "BitmapSubtitleChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func bytes(_ value: Int, _ count: Int) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
    static func segment(_ time: Int, _ type: UInt8, _ body: Data) -> Data {
        Data("PG".utf8) + bytes(time * 90_000, 4) + bytes(0, 4) + Data([type]) + bytes(body.count, 2) + body
    }
    static func composition(_ time: Int, visible: Bool, epoch: Bool = false) -> Data {
        var body = bytes(1920, 2) + bytes(1080, 2) + Data([0x10]) + bytes(time, 2)
        body += Data([epoch ? 0x80 : 0, 0, 0, visible ? 1 : 0])
        if visible { body += bytes(0, 2) + Data([0, 0]) + bytes(460, 2) + bytes(850, 2) }
        return segment(time, 0x16, body)
    }
    static func picture(_ text: String) throws -> Data {
        let width = 1000, height = 90
        var grayscale = [UInt8](repeating: 0, count: width * height)
        try grayscale.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw NSError(domain: "Fixture", code: 1)
            }
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 48, nil)
            let string = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
            context.textPosition = CGPoint(x: 15, y: 25)
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        var rle = Data()
        for y in 0..<height {
            var x = 0
            while x < width {
                let color: UInt8 = grayscale[y * width + x] >= 100 ? 1 : 0
                var count = 1
                while x + count < width && (grayscale[y * width + x + count] >= 100 ? UInt8(1) : 0) == color { count += 1 }
                rle += Data([0, UInt8(0xc0 | (count >> 8)), UInt8(count & 255), color])
                x += count
            }
            rle += Data([0, 0])
        }
        return bytes(0, 2) + Data([0, 0xc0]) + bytes(rle.count + 4, 3) + bytes(width, 2) + bytes(height, 2) + rle
    }
    static func fixture() throws -> Data {
        var data = Data()
        for (start, end, text) in [(2, 8, "Across the boundary"), (10, 14, "Ciao mondo, perché è già tardi"), (16, 20, "")] {
            data += composition(start, visible: true, epoch: true)
            data += segment(start, 0x17, Data([1, 0]) + bytes(460, 2) + bytes(850, 2) + bytes(1000, 2) + bytes(90, 2))
            data += segment(start, 0x14, Data([0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255]))
            data += segment(start, 0x15, try picture(text))
            data += segment(start, 0x80, Data())
            data += composition(end, visible: false)
            data += segment(end, 0x80, Data())
        }
        return data
    }
    static func splitObjects(_ sup: Data) -> Data {
        var at = 0, result = Data()
        while at < sup.count {
            let count = Int(sup[at + 11]) << 8 | Int(sup[at + 12])
            let body = sup.subdata(in: at + 13..<at + 13 + count)
            if sup[at + 10] == 0x15, body.count > 64 {
                let time = sup[at + 2..<at + 6].reduce(0) { ($0 << 8) | Int($1) } / 90_000
                var first = Data(body.prefix(64)); first[3] = 0x80
                let last = Data(body.prefix(3)) + Data([0x40]) + body.dropFirst(64)
                result += segment(time, 0x15, first) + segment(time, 0x15, last)
            } else { result += sup[at..<at + 13 + count] }
            at += 13 + count
        }
        return result
    }
    static func main() async {
        do { try await run() }
        catch { print("FAIL bitmap subtitles: \(error)"); exit(1) }
    }
    static func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try check(predicate(), "Controller OCR transition timed out")
    }
    static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let sup = try fixture()
        if CommandLine.arguments.contains("--generate") {
            try sup.write(to: directory.appendingPathComponent("captions.sup"))
            return
        }
        let decoded = try BitmapSubtitles.decode(sup, start: 6, end: 12)
        try check(decoded.count == 2 && decoded[0].start == 2 && decoded[0].end == 8 && decoded[1].start == 10 && decoded[1].end == 14, "PGS timing/clear/carry-in")
        let split = try BitmapSubtitles.decode(splitObjects(sup), start: 6, end: 12)
        try check(split.count == decoded.count && split[0].pixels == decoded[0].pixels, "Fragmented PGS object sequence")
        var cropped = sup; cropped[27] = 0x80
        do { _ = try BitmapSubtitles.decode(cropped, start: 6, end: 12); try check(false, "Cropped PGS was silently misplaced") } catch is AppFailure { }
        let ocr = BitmapSubtitles()
        let web = try await ocr.webVTT(sup, start: 6, end: 12, language: "ita")
        let track = try ExternalSubtitles(data: web)
        try check(track.cues.count == 2 && track.cues[0].text == "Across the boundary" && track.cues[1].text == "Ciao mondo, perché è già tardi", "Actual English/Italian Vision recognition")
        try check(track.cues[0].settings.contains("line:78.704%,start") && track.cues[0].settings.contains("position:50.000%,center"), "Image placement")
        let afterClear = try await ocr.webVTT(sup, start: 8, end: 10)
        try check(String(decoding: afterClear, as: UTF8.self) == "WEBVTT\n\n", "Clear cue leaked text")
        let unreadable = try await ocr.webVTT(sup, start: 16, end: 20)
        try check(String(decoding: unreadable, as: UTF8.self).contains("[Subtitle could not be recognized]"), "Unreadable cue did not produce a visible fallback")
        let repeated = try await ocr.webVTT(sup, start: 6, end: 12, language: "ita")
        try check(repeated == web, "Cached OCR changed text or timing")
        for malformed in [Data(sup.prefix(12)), Data(repeating: 0, count: 8 * 1024 * 1024 + 1),
                          composition(2, visible: true) + segment(2, 0x80, Data()),
                          Data(sup.prefix(100))] {
            do { _ = try BitmapSubtitles.decode(malformed, start: 6, end: 12); try check(false, "Malformed or missing PGS state accepted") }
            catch is AppFailure { }
        }
        let cancelled = Task { try Task.checkCancellation(); return try await ocr.webVTT(sup, start: 6, end: 12, language: "ita") }
        cancelled.cancel()
        do { _ = try await cancelled.value; try check(false, "Cancelled OCR published text") } catch is CancellationError { }
        let inFlightOCR = BitmapSubtitles()
        let started = Date()
        let inFlight = Task { try await inFlightOCR.webVTT(sup, start: 6, end: 12) }
        try await Task.sleep(for: .milliseconds(10))
        inFlight.cancel()
        do { _ = try await inFlight.value; try check(false, "In-flight OCR published text after cancellation") } catch is CancellationError { }
        try check(Date().timeIntervalSince(started) < 5, "In-flight OCR cancellation did not release its worker")
        let oldClear = composition(0, visible: false) + segment(0, 0x80, Data())
        try check(try BitmapSubtitles.decode(oldClear, start: 80, end: 86).isEmpty, "Long clear gap invented a caption")
        do { _ = try BitmapSubtitles.decode(sup, start: 0, end: 61); try check(false, "Oversized OCR window accepted") } catch is AppFailure { }
        print("PASS real Vision English/Italian OCR, PGS timing/clear/carry-in/position, cache, malformed bounds and cancellation")
        let local = directory.appendingPathComponent("bitmap.mkv")
        var aiEnvironment = ProcessInfo.processInfo.environment
        aiEnvironment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let aiSource = ResolvedSource(url: local, needsPreparation: true, conversionPolicy: .allowVideo)
            .withImageSubtitleRecognition(true).withEnhancement(.cleanup1080)
        do {
            let unexpected = try await MediaPreparer(environment: aiEnvironment,
                preferences: PreparationPreferences(aiBeforePlayback: true, noiseReduction: .gpu)).prepare(aiSource)
            unexpected.stop(); await unexpected.waitForProducer()
            try check(false, "Preparation before playback silently enabled complete PGS OCR")
        } catch let failure as AppFailure {
            try check(failure.code == .unsupportedOperation && failure.message.contains("rolling preparation"),
                      "Effective complete mode did not reject rolling-only OCR")
        }
        let index = try await RemoteRemuxIndex.subtitles(url: local, headers: [:], streams: [2])
        print("PASS synthetic Matroska PGS index (\(index.tracks[0].cues.count) cues)")
        guard let fragment = try await index.fragment(track: 0, start: 6, end: 12, bitmapContext: true) else {
            throw NSError(domain: "FixtureIndex", code: 1)
        }
        try fragment.write(to: directory.appendingPathComponent("fragment.mkv"))
        guard let ffmpeg = HelperExecutables(environment: ProcessInfo.processInfo.environment).executable("ffmpeg", override: "AIRTHROW_FFMPEG") else {
            throw AppFailure(.unsupportedOperation, "Synthetic checks require FFmpeg.")
        }
        _ = try await HelperProcess.run(executable: ffmpeg, arguments: ["-v", "error", "-nostdin", "-n", "-copyts", "-i", directory.appendingPathComponent("fragment.mkv").path, "-map", "0:s:0", "-c:s", "copy", "-f", "sup", directory.appendingPathComponent("fragment.sup").path], timeout: .seconds(20), outputLimit: 4096)
        let fragmentCues = try BitmapSubtitles.decode(Data(contentsOf: directory.appendingPathComponent("fragment.sup")), start: 6, end: 12)
        try check(fragmentCues.count == 2 && fragmentCues[0].end == 8, "Indexed PGS fragment lost clear/state")
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        environment.removeValue(forKey: "AIRTHROW_PREPARATION_MODE")
        let preferences = PreparationPreferences(maximumBytes: 64 * 1024 * 1024, windowSeconds: 12)
        let source = ResolvedSource(url: local, needsPreparation: true, delivery: .file).withImageSubtitleRecognition(true)
        try check(source.recognizeImageSubtitles && source.needsPreparationPipeline && !source.withImageSubtitleRecognition(false).recognizeImageSubtitles, "OCR source opt-in")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        for remote in [false, true] {
            let server = remote ? try await MediaHTTPServer.start(file: local, host: "127.0.0.1") : nil
            let selected = remote ? source.withPreparationInput(server!.url!) : source
            let media = try await MediaPreparer(environment: environment, preferences: preferences).prepare(selected)
            do {
                try check(media.usesBoundedCache, "OCR forced complete preparation")
                let (master, _) = try await session.data(from: media.url)
                let root = media.url.deletingLastPathComponent()
                try check(String(decoding: master, as: UTF8.self).contains("(OCR)"), "OCR rendition not labeled")
                let (crossing, response) = try await session.data(from: root.appendingPathComponent("subtitle0-segment000001.vtt"))
                let crossingText = String(decoding: crossing, as: UTF8.self)
                try check((response as? HTTPURLResponse)?.statusCode == 200 && crossingText.contains("Across the boundary") && crossingText.contains("00:00:08.000") && crossingText.contains("X-TIMESTAMP-MAP"), "HLS crossing/seek OCR cue")
                let (cleared, _) = try await session.data(from: root.appendingPathComponent("subtitle0-segment000003.vtt"))
                try check(!String(decoding: cleared, as: UTF8.self).contains("Ciao mondo") && String(decoding: cleared, as: UTF8.self).contains("[Subtitle could not be recognized]"), "HLS clear or unreadable-cue video preservation")
                let asset = AVURLAsset(url: media.url)
                let group = try await asset.loadMediaSelectionGroup(for: .legible)
                try check(group?.options.count == 1, "Native selectable OCR track missing")
                let (_, privateResponse) = try await session.data(from: root.appendingPathComponent("subtitle0-input.sup"))
                try check((privateResponse as? HTTPURLResponse)?.statusCode == 404, "Private PGS input exposed")
            } catch { media.stop(); await media.waitForProducer(); server?.stop(); throw error }
            media.stop(); await media.waitForProducer(); server?.stop()
        }
        do {
            let media = try await MediaPreparer(environment: environment, preferences: preferences).prepare(source, mode: .completeFile)
            media.stop(); await media.waitForProducer(); try check(false, "Complete-file OCR silently accepted")
        } catch let error as AppFailure { try check(error.message.contains("OCR"), "Unsupported OCR mode lost its explanation") }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("vobsub.mkv").path) {
            do {
                let media = try await MediaPreparer(environment: environment, preferences: preferences).prepare(
                    ResolvedSource(url: directory.appendingPathComponent("vobsub.mkv"), needsPreparation: true, delivery: .file).withImageSubtitleRecognition(true))
                media.stop(); await media.waitForProducer(); try check(false, "Unsupported DVD/VobSub OCR silently accepted")
            } catch let error as AppFailure { try check(error.message.contains("VobSub"), "VobSub rejection lost its explanation") }
        }
        print("PASS local/remote indexed PGS, bounded HLS rendition, seek/crossing/clear clocks, native subtitle selection and private input denial")
        let defaultsName = "AirThrow.BitmapSubtitleChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let player = AVPlayer(); player.volume = 0
        let preparationEnvironment = environment
        let controller = PlaybackController(player: player, showReceiverWaitingScreen: false,
            resolveSource: { ResolvedSource(url: $0, needsPreparation: true, delivery: .file) },
            historyStore: MediaHistoryStore(defaults: nil), allowVideoConversion: false, preferQuality: false,
            playbackDefaults: defaults,
            xtreamCatalogStore: XtreamCatalogStore(directory: directory.appendingPathComponent("synthetic-catalogs")),
            xtreamCatalogDefaults: defaults,
            prepareSource: { try await MediaPreparer(environment: preparationEnvironment, preferences: preferences).prepare($0) },
            afterPlaybackBehavior: { .keepConnected }, integratesWithSystemPlayback: false)
        defer { controller.shutdown() }
        controller.setLocalDebugPlayback(true, showWindow: false)
        try controller.load(local.path)
        try await waitUntil { controller.canAddExternalSubtitles }
        try check(!controller.recognizeImageSubtitles, "OCR was enabled without per-video opt-in")
        try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false, recognizeImageSubtitles: true)
        try await waitUntil { controller.snapshot.subtitleOptions?.contains { $0.label.contains("(OCR)") } == true && controller.snapshot.state != .loading }
        try check(controller.recognizeImageSubtitles && controller.player === player, "OCR toggle replaced the shared player")
        try controller.selectSource("automatic")
        try await waitUntil { controller.snapshot.subtitleOptions?.contains { $0.label.contains("(OCR)") } == true && controller.snapshot.state != .loading }
        try check(controller.recognizeImageSubtitles, "Quality reload lost OCR opt-in")
        try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false, recognizeImageSubtitles: false)
        try await waitUntil { controller.canAddExternalSubtitles && controller.snapshot.state != .loading }
        try check(!controller.recognizeImageSubtitles && !(controller.snapshot.subtitleOptions?.contains { $0.label.contains("(OCR)") } ?? false), "Turning OCR off retained OCR tracks")
        try controller.applyVideoOptions(sourceID: nil, enhancement: .original, output4K: false, recognizeImageSubtitles: true)
        try await waitUntil { controller.recognizeImageSubtitles && controller.canAddExternalSubtitles && controller.snapshot.state != .loading }
        controller.stop()
        try check(!controller.recognizeImageSubtitles, "Stop retained per-video OCR opt-in")
        try controller.load(local.path)
        try await waitUntil { controller.canAddExternalSubtitles }
        try check(!controller.recognizeImageSubtitles, "New video inherited OCR opt-in")
        await controller.shutdownAndWait()
        print("PASS headless controller OCR opt-in/off, quality reload, shared player, Stop/new-video reset")
    }
}
