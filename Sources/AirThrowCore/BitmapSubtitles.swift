import Foundation
import CoreGraphics
import CryptoKit
import Vision
import CoreML

/// In-memory OCR cache; temporary WebVTT sidecars share the prepared-media lifetime.
actor BitmapSubtitles {
    struct Picture: Sendable {
        let start: Double
        var end: Double
        let width: Int
        let height: Int
        let x: Int
        let y: Int
        let canvasWidth: Int
        let canvasHeight: Int
        let pixels: Data
    }
    private static let unrecognized = "[Subtitle could not be recognized]"
    // A slow native cancellation may outlive the deadline; only one worker can remain in flight.
    final class RecognitionRequest: @unchecked Sendable {
        let value = VNRecognizeTextRequest()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?
        private var result: Result<String, Error>?
        private var timer: DispatchWorkItem?
        private var running = false
        var isSettled: Bool { lock.lock(); defer { lock.unlock() }; return result != nil }
        var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

        func begin(_ continuation: CheckedContinuation<String, Error>, timeout: TimeInterval) -> Bool {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result); return false }
            self.continuation = continuation; running = true
            let timer = DispatchWorkItem { [weak self] in self?.settle(.success(BitmapSubtitles.unrecognized)) }
            self.timer = timer
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            lock.unlock()
            return true
        }
        func cancel() { settle(.failure(CancellationError())) }
        func finish(_ result: Result<String, Error>) { settle(result, completed: true) }
        private func settle(_ result: Result<String, Error>, completed: Bool = false) {
            lock.lock()
            if completed { running = false }
            guard self.result == nil else { lock.unlock(); return }
            self.result = result
            let continuation = continuation, timer = timer
            self.continuation = nil; self.timer = nil
            lock.unlock()
            timer?.cancel()
            if !completed { DispatchQueue.global(qos: .utility).async { self.value.cancel() } }
            continuation?.resume(with: result)
        }
    }
    private let recognitionTimeout: TimeInterval
    private var pendingRequest: RecognitionRequest?
    init(recognitionTimeout: TimeInterval = 4) { self.recognitionTimeout = min(4, max(0, recognitionTimeout)) }
    private var recognized: [SHA256.Digest: String] = [:]
    private var order: [SHA256.Digest] = []

    static func failure(_ detail: String) -> AppFailure {
        AppFailure(.unsupportedOperation, "Image subtitle OCR: " + detail)
    }

    func webVTT(_ data: Data, start: Double, end: Double, language: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        let pictures = try Self.decode(data, start: start, end: end)
        var output = "WEBVTT\n\n"
        for picture in pictures {
            try Task.checkCancellation()
            let key = SHA256.hash(data: picture.pixels + Data("\(picture.width)x\(picture.height):\(language ?? "")".utf8))
            let text: String
            if let cached = recognized[key] { text = cached }
            else {
                let began = Date()
                while let pending = pendingRequest, pending.isRunning, !pending.isSettled {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let remaining = max(0, recognitionTimeout - Date().timeIntervalSince(began))
                if pendingRequest?.isRunning == true || remaining == 0 { text = Self.unrecognized }
                else {
                    let request = RecognitionRequest()
                    pendingRequest = request
                    text = try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            guard request.begin(continuation, timeout: remaining) else { return }
                            DispatchQueue.global(qos: .utility).async {
                                guard !request.isSettled else { request.finish(.failure(CancellationError())); return }
                                request.finish(Result { try Self.recognize(picture, language: language, request: request.value) })
                            }
                        }
                    } onCancel: { request.cancel() }
                    if pendingRequest === request, !request.isRunning { pendingRequest = nil }
                }
                try Task.checkCancellation()
                if order.count == 64 { recognized.removeValue(forKey: order.removeFirst()) }
                recognized[key] = text; order.append(key)
            }
            let position = (Double(picture.x) + Double(picture.width) / 2) / Double(picture.canvasWidth) * 100
            let line = Double(picture.y) / Double(picture.canvasHeight) * 100
            output += "\(Self.stamp(picture.start)) --> \(Self.stamp(picture.end)) "
                + String(format: "line:%.3f%%,start position:%.3f%%,center align:center\n", locale: Locale(identifier: "en_US_POSIX"), line, position)
                + text + "\n\n"
        }
        return Data(output.utf8)
    }

    private static func recognize(_ picture: Picture, language: String?, request: VNRecognizeTextRequest) throws -> String {
        try Task.checkCancellation()
        guard let provider = CGDataProvider(data: picture.pixels as CFData),
              let image = CGImage(width: picture.width, height: picture.height, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: picture.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw failure("Invalid subtitle image.") }
        request.recognitionLevel = .fast
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        // Avoid cold Neural Engine model compilation on the first subtitle in a desktop app.
        let stages = try request.supportedComputeStageDevices
        guard !stages.isEmpty else { throw failure("CPU text recognition is unavailable. Try external text subtitles.") }
        for (stage, devices) in stages {
            guard let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) else {
                throw failure("CPU text recognition is unavailable. Try external text subtitles.")
            }
            request.setComputeDevice(cpu, for: stage)
        }
        let languages = ["eng": "en-US", "en": "en-US", "ita": "it-IT", "it": "it-IT", "fra": "fr-FR", "fre": "fr-FR", "fr": "fr-FR", "deu": "de-DE", "ger": "de-DE", "de": "de-DE", "spa": "es-ES", "es": "es-ES", "por": "pt-BR", "pt": "pt-BR"]
        if let language, let preferred = languages[language.lowercased()],
           try request.supportedRecognitionLanguages().contains(preferred) { request.recognitionLanguages = [preferred] }
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { try Task.checkCancellation(); throw failure("On-device text recognition failed. Try external text subtitles.") }
        try Task.checkCancellation()
        let results = (request.results ?? []).sorted {
            $0.boundingBox.midY == $1.boundingBox.midY
                ? $0.boundingBox.minX < $1.boundingBox.minX : $0.boundingBox.midY > $1.boundingBox.midY
        }
        guard results.count <= 64 else { throw failure("Too many recognized lines in one subtitle image.") }
        guard !results.isEmpty else { return Self.unrecognized }
        var lines: [String] = []
        for result in results {
            guard let candidate = result.topCandidates(1).first, candidate.confidence >= 0.5 else {
                return Self.unrecognized
            }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.count <= 2048,
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw failure("Invalid recognized text.") }
            lines.append(text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;"))
        }
        let text = lines.joined(separator: "\n")
        guard text.utf8.count <= 16_384 else { throw failure("Recognized cue exceeds the text limit.") }
        return text
    }

    private static func stamp(_ seconds: Double) -> String {
        let ms = Int64((seconds * 1000).rounded())
        return String(format: "%02lld:%02lld:%02lld.%03lld", locale: Locale(identifier: "en_US_POSIX"),
            ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// Decode bounded SUP display sets. Missing epoch state, unfinished objects and cropped compositions fail closed.
    static func decode(_ data: Data, start: Double, end: Double) throws -> [Picture] {
        guard data.count <= 8 * 1024 * 1024, start.isFinite, end.isFinite, start >= 0,
              end > start, end <= 86_400, end - start <= 60 else { throw failure("Subtitle window exceeds the safety limit.") }
        var offset = 0, segments = 0, epoch = false
        var palettes: [Int: [Int: [UInt8]]] = [:]
        struct Object { var width: Int; var height: Int; var remaining: Int; var complete: Bool; var bytes: Data }
        struct Placement { let id: Int; let window: Int; let x: Int; let y: Int }
        var objects: [Int: Object] = [:]
        var windows: [Int: CGRect] = [:]
        var placements: [Placement] = [], paletteID = 0, canvasWidth = 0, canvasHeight = 0
        var pending: [Picture] = [], output: [Picture] = []
        var compositionTime: Double?, previousTime = -Double.infinity
        var unresolvedStart: Double?
        func integer(_ bytes: Data, _ at: Int, _ size: Int) throws -> Int {
            guard at >= 0, size > 0, at + size <= bytes.count else { throw failure("Truncated PGS display set.") }
            return bytes[at..<at + size].reduce(0) { ($0 << 8) | Int($1) }
        }
        func finish(_ time: Double) throws {
            if let unresolvedStart, unresolvedStart < end && time > start {
                throw failure("The seek window has no complete PGS epoch. Try external text subtitles.")
            }
            unresolvedStart = nil
            for var picture in pending {
                guard time >= picture.start else { throw failure("Invalid PGS timing.") }
                picture.end = time
                if picture.start < end && picture.end > start { output.append(picture) }
            }
            pending.removeAll()
            guard output.count <= 256, output.reduce(0, { $0 + $1.pixels.count }) <= 64 * 1024 * 1024 else { throw failure("Too many subtitle images in one window.") }
        }
        while offset < data.count {
            try Task.checkCancellation()
            segments += 1
            guard segments <= 4096, offset + 13 <= data.count,
                  data[offset] == 0x50, data[offset + 1] == 0x47 else { throw failure("Invalid PGS packet.") }
            let time = Double(try integer(data, offset + 2, 4)) / 90_000
            let type = data[offset + 10], count = try integer(data, offset + 11, 2)
            guard time >= previousTime, time < 86_400, offset + 13 + count <= data.count else { throw failure("Invalid PGS packet timing or size.") }
            previousTime = time
            let body = data.subdata(in: offset + 13..<offset + 13 + count)
            offset += 13 + count
            guard type == 0x16 || compositionTime != nil else { throw failure("PGS segment has no active display set.") }
            switch type {
            case 0x16: // Presentation composition starts or clears a display.
                guard compositionTime == nil else { throw failure("Unfinished PGS display set.") }
                try finish(time)
                if time >= end { return output }
                guard body.count >= 11 else { throw failure("Truncated PGS composition.") }
                canvasWidth = try integer(body, 0, 2); canvasHeight = try integer(body, 2, 2)
                guard canvasWidth > 0, canvasHeight > 0, canvasWidth <= 4096, canvasHeight <= 2160 else { throw failure("PGS canvas exceeds 4K.") }
                guard [0, 0x40, 0x80].contains(body[7]) else { throw failure("Invalid PGS composition state.") }
                if body[7] & 0xc0 != 0 { palettes.removeAll(); objects.removeAll(); windows.removeAll(); epoch = true }
                paletteID = Int(body[9]); placements.removeAll()
                let count = Int(body[10])
                guard count <= 8, body.count == 11 + count * 8 else { throw failure("Cropped or oversized PGS compositions are unsupported.") }
                for index in 0..<count {
                    let at = 11 + index * 8
                    guard body[at + 3] & 0x80 == 0 else { throw failure("Cropped PGS objects are unsupported.") }
                    placements.append(try Placement(id: integer(body, at, 2), window: Int(body[at + 2]), x: integer(body, at + 4, 2), y: integer(body, at + 6, 2)))
                }
                compositionTime = time
            case 0x14: // Palette: convert YCrCb to RGB, flattening transparency on black.
                guard body.count >= 2, (body.count - 2) % 5 == 0 else { throw failure("Invalid PGS palette.") }
                let id = Int(body[0]); var palette = palettes[id] ?? [:]
                for at in stride(from: 2, to: body.count, by: 5) {
                    let y = Double(body[at + 1]), cr = Double(body[at + 2]) - 128, cb = Double(body[at + 3]) - 128
                    let alpha = Double(body[at + 4]) / 255
                    func channel(_ value: Double) -> UInt8 { UInt8(max(0, min(255, value * alpha)).rounded()) }
                    palette[Int(body[at])] = [channel(y + 1.402 * cr), channel(y - 0.344136 * cb - 0.714136 * cr), channel(y + 1.772 * cb), 255]
                }
                palettes[id] = palette
                guard palettes.count <= 8 else { throw failure("PGS palette cache exceeds the limit.") }
            case 0x15: // Objects may be split across multiple segments.
                guard body.count >= 4 else { throw failure("Truncated PGS object.") }
                let id = try integer(body, 0, 2), flags = body[3]
                var at = 4
                if flags & 0x80 != 0 {
                    guard body.count >= 11 else { throw failure("Truncated PGS object header.") }
                    let size = try integer(body, 4, 3), width = try integer(body, 7, 2), height = try integer(body, 9, 2)
                    guard size >= 4, size <= 4 * 1024 * 1024, width > 0, height > 0,
                          width <= 4096, height <= 2160, width * height <= 4 * 1024 * 1024 else { throw failure("PGS object exceeds the safety limit.") }
                    objects[id] = Object(width: width, height: height, remaining: size - 4, complete: false, bytes: Data()); at = 11
                }
                guard var object = objects[id], object.remaining >= body.count - at else { throw failure("Incomplete PGS object state.") }
                object.bytes += body[at...]; object.remaining -= body.count - at
                guard flags & 0x40 == 0 || object.remaining == 0 else { throw failure("Truncated PGS object sequence.") }
                object.complete = flags & 0x40 != 0
                objects[id] = object
                guard objects.count <= 64, objects.values.reduce(0, { $0 + $1.bytes.count }) <= 8 * 1024 * 1024 else { throw failure("PGS object cache exceeds the limit.") }
            case 0x17: // Window definitions are bounded by the canvas; placement uses PCS coordinates.
                guard let count = body.first, count <= 8, body.count == 1 + Int(count) * 9 else { throw failure("Invalid PGS windows.") }
                for at in stride(from: 1, to: body.count, by: 9) {
                    let x = try integer(body, at + 1, 2), y = try integer(body, at + 3, 2)
                    let width = try integer(body, at + 5, 2), height = try integer(body, at + 7, 2)
                    guard width > 0, height > 0, x + width <= canvasWidth, y + height <= canvasHeight else { throw failure("PGS window exceeds its canvas.") }
                    windows[Int(body[at])] = CGRect(x: x, y: y, width: width, height: height)
                    guard windows.count <= 8 else { throw failure("Too many PGS windows.") }
                }
            case 0x80:
                guard body.isEmpty, let time = compositionTime else { throw failure("Invalid PGS display end.") }
                if !placements.isEmpty {
                    guard epoch, let palette = palettes[paletteID] else {
                        unresolvedStart = time; compositionTime = nil; continue
                    }
                    for placement in placements {
                        guard let object = objects[placement.id], object.remaining == 0, object.complete,
                              let window = windows[placement.window],
                              window.contains(CGRect(x: placement.x, y: placement.y, width: object.width, height: object.height)),
                              placement.x + object.width <= canvasWidth, placement.y + object.height <= canvasHeight else { throw failure("Incomplete PGS display state.") }
                        guard pending.reduce(0, { $0 + $1.pixels.count }) + object.width * object.height * 4 <= 16 * 1024 * 1024 else { throw failure("PGS display exceeds 16 MiB.") }
                        let pixels = try raster(object.bytes, width: object.width, height: object.height, palette: palette)
                        pending.append(Picture(start: time, end: time, width: object.width, height: object.height,
                            x: placement.x, y: placement.y, canvasWidth: canvasWidth, canvasHeight: canvasHeight, pixels: pixels))
                    }
                }
                compositionTime = nil
            default: throw failure("Unknown PGS display segment.")
            }
        }
        guard compositionTime == nil else { throw failure("Unfinished PGS display set.") }
        // A following composition or clear defines the end; never invent an end for a still image.
        if unresolvedStart != nil || pending.contains(where: { $0.start < end }) { throw failure("No complete image and clear cue were found inside the bounded PGS window.") }
        return output
    }

    private static func raster(_ bytes: Data, width: Int, height: Int, palette: [Int: [UInt8]]) throws -> Data {
        var pixels = Data(repeating: 0, count: width * height * 4)
        var at = 0, x = 0, y = 0
        while at < bytes.count {
            try Task.checkCancellation()
            let value = Int(bytes[at]); at += 1
            var count = 1, color = value
            if value == 0 {
                guard at < bytes.count else { throw failure("Truncated PGS run.") }
                let flags = Int(bytes[at]); at += 1
                if flags == 0 {
                    guard x <= width, y < height else { throw failure("Invalid PGS scan line.") }
                    x = 0; y += 1; continue
                }
                count = flags & 0x3f
                if flags & 0x40 != 0 {
                    guard at < bytes.count else { throw failure("Truncated PGS run length.") }
                    count = count << 8 | Int(bytes[at]); at += 1
                }
                color = 0
                if flags & 0x80 != 0 {
                    guard at < bytes.count else { throw failure("Truncated PGS run color.") }
                    color = Int(bytes[at]); at += 1
                }
            }
            guard count > 0, y < height, x + count <= width,
                  let rgba = color == 0 && palette[0] == nil ? [UInt8(0), 0, 0, 255] : palette[color] else { throw failure("Invalid PGS pixels or palette reference.") }
            for pixel in x..<x + count { pixels.replaceSubrange((y * width + pixel) * 4..<(y * width + pixel + 1) * 4, with: rgba) }
            x += count
        }
        guard y == height, x == 0 else { throw failure("Incomplete PGS raster.") }
        return pixels
    }
}
