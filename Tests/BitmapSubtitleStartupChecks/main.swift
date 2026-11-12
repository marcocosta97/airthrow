import Foundation
import AppKit
@testable import AirThrowCore

@main @MainActor struct BitmapSubtitleStartupChecks {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw NSError(domain: "BitmapSubtitleStartupChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try await run(); app.terminate(nil) }
            catch { print("FAIL AppKit OCR startup:", error); exit(1) }
        }
        app.run()
    }
    static func run() async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let began = Date()
        let ocr = BitmapSubtitles()
        async let english = ocr.webVTT(data, start: 2, end: 8, language: "eng")
        async let italian = ocr.webVTT(data, start: 10, end: 14, language: "ita")
        let (englishData, italianData) = try await (english, italian)
        try check(String(decoding: englishData, as: UTF8.self).contains("Across the boundary"), "Concurrent English OCR missing")
        try check(String(decoding: italianData, as: UTF8.self).contains("Ciao mondo, perché è già tardi"), "Concurrent Italian OCR/diacritics missing")
        try check(Date().timeIntervalSince(began) < 4, "Fresh AppKit OCR exceeded the image deadline")
        print("PASS fresh NSApplication CPU OCR exact English/Italian/diacritics, parallel windows", Date().timeIntervalSince(began))

        let pending = BitmapSubtitles.RecognitionRequest()
        let deadline = Date()
        let timed = try await withCheckedThrowingContinuation { continuation in
            _ = pending.begin(continuation, timeout: 0.02)
        }
        try check(timed == "[Subtitle could not be recognized]" && Date().timeIntervalSince(deadline) < 1,
                  "Native OCR deadline did not return a bounded visible fallback")
        try check(pending.isRunning, "Deadline forgot the still-running native worker")
        pending.finish(.success("late native result"))
        try check(!pending.isRunning, "Native completion did not release its worker slot")

        let completed = BitmapSubtitles.RecognitionRequest()
        let immediate = try await withCheckedThrowingContinuation { continuation in
            if completed.begin(continuation, timeout: 0.02) { completed.finish(.success("completed")) }
        }
        try await Task.sleep(for: .milliseconds(50))
        try check(immediate == "completed" && !completed.isRunning, "Deadline fired after early native completion")
        let cancelled = BitmapSubtitles.RecognitionRequest()
        cancelled.cancel()
        do {
            _ = try await withCheckedThrowingContinuation { continuation in
                _ = cancelled.begin(continuation, timeout: 0.02)
            } as String
            try check(false, "Pre-cancelled OCR installed a new deadline")
        } catch is CancellationError { }
        try await Task.sleep(for: .milliseconds(50))
        try check(!cancelled.isRunning, "Pre-cancelled OCR launched a native worker")
        let fallback = try await BitmapSubtitles(recognitionTimeout: 0).webVTT(data, start: 2, end: 8)
        try check(String(decoding: fallback, as: UTF8.self).contains("[Subtitle could not be recognized]"), "Timed-out image lost its visible cue")
        let active = BitmapSubtitles()
        let job = Task { try await active.webVTT(data, start: 6, end: 12) }
        try await Task.sleep(for: .milliseconds(2))
        job.cancel()
        do { _ = try await job.value; try check(false, "User cancellation returned a timeout cue") } catch is CancellationError { }
        print("PASS OCR deadline, late worker completion, timer cleanup and user cancellation")
    }
}
