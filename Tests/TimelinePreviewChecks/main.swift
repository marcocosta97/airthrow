#if SWIFT_PACKAGE
@testable import AirThrowCore
#endif
import Foundation
import AVFoundation
import ImageIO

@main
@MainActor
struct TimelinePreviewChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "TimelinePreviewChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func hasRequestedFrameMarker(_ data: Data?) -> Bool {
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let sample = image.cropping(to: CGRect(x: 8, y: 8, width: 1, height: 1)) else { return false }
        var pixel = [UInt8](repeating: 0, count: 4)
        return pixel.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return bytes[2] > 180 && bytes[0] < 80 && bytes[1] < 80
        }
    }
    static func wait(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try check(predicate(), "Timed out waiting for a preview")
    }
    static func main() async {
        do { try await run() }
        catch { print("FAIL timeline preview checks: \(error.localizedDescription)"); exit(1) }
    }
    static func run() async throws {
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let asset = AVURLAsset(url: fixture)
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: .zero).image
        let store = TimelinePreviewStore(capacity: 3, debounce: .milliseconds(30), timeout: .seconds(1))
        var calls: [Double] = []
        var cancellations = 0
        store.configure(generate: { seconds in calls.append(seconds); return frame }, cancel: { cancellations += 1 })
        store.show(at: 1.1); store.show(at: 1.8); store.show(at: 2.1)
        try await wait { store.image != nil }
        try check(calls == [2], "Rapid hover requests were not coalesced")
        store.show(at: 2.9)
        try await Task.sleep(for: .milliseconds(50))
        try check(calls == [2], "Same second generated twice")
        for second in [3.0, 4.0, 5.0] {
            store.show(at: second)
            try await wait { store.image != nil }
        }
        try check(store.cachedFrameCount == 3, "Image cache exceeded its bound")
        store.show(at: 3.1)
        try check(store.image != nil && calls == [2, 3, 4, 5], "Retained frame did not hit cache")
        store.show(at: 2)
        try await wait { store.image != nil }
        try check(calls.last == 2 && calls.count == 5 && cancellations > 0, "Oldest frame was not evicted")
        print("PASS hover debounce, same-second coalescing, cache reuse and LRU bound")
        store.isEnabled = false
        let previousCalls = calls.count
        store.show(at: 10)
        try await Task.sleep(for: .milliseconds(50))
        try check(store.image == nil && store.cachedFrameCount == 0 && calls.count == previousCalls,
                  "Disabled thumbnails retained images or generated work")
        store.isEnabled = true
        store.show(at: 10)
        try await wait { store.image != nil }
        try check(calls.count == previousCalls + 1, "Re-enabled thumbnails did not resume")
        var disabledPending: CheckedContinuation<CGImage?, Never>?
        store.configure(generate: { _ in await withCheckedContinuation { disabledPending = $0 } })
        store.show(at: 11)
        try await wait { disabledPending != nil }
        store.isEnabled = false
        disabledPending?.resume(returning: frame)
        try await Task.sleep(for: .milliseconds(30))
        try check(store.image == nil && store.cachedFrameCount == 0, "Disabling accepted an in-flight frame")
        store.isEnabled = true
        print("PASS disabling clears cached images, blocks generation and rejects in-flight frames; re-enable resumes")


        var pending: CheckedContinuation<CGImage?, Never>?
        store.configure(generate: { _ in await withCheckedContinuation { pending = $0 } })
        store.show(at: 7)
        try await wait { pending != nil }
        store.configure(generate: { _ in nil })
        pending?.resume(returning: frame); pending = nil
        try await Task.sleep(for: .milliseconds(30))
        try check(store.image == nil && store.cachedFrameCount == 0, "Replaced source accepted a stale image")
        store.show(at: .nan); store.show(at: -.infinity); store.show(at: -1)
        try check(store.image == nil, "Invalid request produced an image")
        print("PASS load replacement cancels work and rejects stale or invalid results")

        let timeoutStore = TimelinePreviewStore(debounce: .zero, timeout: .milliseconds(40))
        timeoutStore.configure(generate: { _ in await withCheckedContinuation { pending = $0 } })
        timeoutStore.show(at: 1)
        try await wait { pending != nil }
        try await Task.sleep(for: .milliseconds(80))
        pending?.resume(returning: frame); pending = nil
        try await Task.sleep(for: .milliseconds(20))
        try check(timeoutStore.image == nil, "Timed-out image was accepted")
        print("PASS preview deadline rejects late decoder output")

        store.configure(url: fixture)
        store.show(at: 1)
        try await wait { store.image != nil }
        try check(store.image!.width <= 320 && store.image!.height <= 180, "Native thumbnail exceeded pixel bound")
        store.hide()
        try check(store.image == nil, "Pointer exit retained the visible image")
        print("PASS native asynchronous frame extraction from synthetic MP4")

        for filename in ["fixture.mkv", "fragmented.mkv"] {
            let source = ResolvedSource(url: fixture.deletingLastPathComponent().appendingPathComponent(filename), needsPreparation: true)
            let prepared = try await MediaPreparer(preferences: PreparationPreferences(remuxCache: true)).prepare(source)
            try check(prepared.usesBoundedCache, "Fixture did not use the chunk cache")
            defer { prepared.stop() }
            let ranges = prepared.readyRanges
            let first = await prepared.timelinePreview(at: 1)
            try check(first?.isEmpty == false, "Prepared frame extraction failed")
            guard let data = first, let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                try check(false, "Prepared frame is not an image"); return
            }
            try check(image.width <= 320 && image.height <= 180, "Prepared frame exceeded pixel bound")
            let later = await prepared.timelinePreview(at: 4)
            try check(later?.isEmpty == false && later != first, "Prepared preview ignored its requested offset")
            let producing = prepared.isProducing
            var notifications = 0
            prepared.onReadyRangesChanged = { notifications += 1 }
            let distant = await prepared.timelinePreview(at: 18)
            try check(hasRequestedFrameMarker(distant) && distant != first && distant != later,
                      "Independent preview failed at an unprepared point")
            try check(prepared.readyRanges == ranges && prepared.isProducing == producing && notifications == 0,
                      "Preview changed cache ranges or production")
            print("PASS retained and distant source previews without cache production: \(filename)")
            prepared.stop()
            try check(await prepared.timelinePreview(at: 18) == nil, "Stopped item restarted preview work")
        }
        let budget = TimelinePreviewReadBudget(size: 100 * 1024 * 1024)
        let initial = budget.headers(method: "GET", requested: ["range": "bytes=8000000-"])
        try check(initial?["range"] == "bytes=8000000-8524287", "Preview range was not clamped")
        for _ in 0..<31 { _ = budget.headers(method: "GET", requested: [:]) }
        try check(budget.remaining == 0 && budget.headers(method: "GET", requested: [:]) == nil,
                  "Preview exceeded its cumulative byte budget")
        let smallBudget = TimelinePreviewReadBudget(size: 10)
        for _ in 0..<64 { _ = smallBudget.headers(method: "GET", requested: ["range": "bytes=0-0"]) }
        try check(smallBudget.headers(method: "GET", requested: [:]) == nil, "Preview request count is unbounded")
        try check(TimelinePreviewReadBudget(size: 10).headers(method: "HEAD", requested: [:]) == nil,
                  "Preview allowed an upstream HEAD to become an unbounded GET")
        try check(TimelinePreviewReadBudget(size: 10).headers(method: "GET", requested: ["range": "bytes=100-"]) == nil,
                  "Invalid preview byte range was accepted")
        let streamURL = URL(string: "http://127.0.0.1/fixture.mkv")!
        func stream() -> HTTPRelayStream {
            HTTPRelayStream(url: streamURL, method: "GET", headers: ["range": "bytes=0-9"],
                credentials: nil, previewSize: 100, rewrite: { data, _ in data },
                send: { _, done in done() }, finish: {})
        }
        let ignoredRange = stream()
        try check(!ignoredRange.received(HTTPURLResponse(url: streamURL, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Length": "100"])!), "Preview accepted a server that ignored Range")
        ignoredRange.cancel()
        let wrongRange = stream()
        try check(!wrongRange.received(HTTPURLResponse(url: streamURL, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 1-10/100", "Content-Length": "10"])!), "Preview accepted a mismatched byte range")
        wrongRange.cancel()
        var overflowResponse = Data()
        let overflow = HTTPRelayStream(url: streamURL, method: "GET", headers: ["range": "bytes=0-9"],
            credentials: nil, previewSize: 100, rewrite: { data, _ in data },
            send: { data, done in overflowResponse.append(data); done() }, finish: {})
        try check(overflow.received(HTTPURLResponse(url: streamURL, statusCode: 206, httpVersion: nil,
            headerFields: ["Content-Range": "bytes 0-9/100"])!), "Exact chunked preview range was rejected")
        overflow.received(Data(repeating: 1, count: 11))
        try check(String(decoding: overflowResponse, as: UTF8.self).hasPrefix("HTTP/1.1 502"),
                  "Preview accepted a response body exceeding its reserved range")
        overflow.cancel()
        print("PASS preview byte/request budgets, exact distant range clamp and range response validation")

        let remoteURL = URL(string: CommandLine.arguments[2])!
        func control(_ action: String) async throws -> Int {
            let url = remoteURL.deletingLastPathComponent().appendingPathComponent("control/" + action)
            let (data, _) = try await URLSession.shared.data(from: url)
            return Int(String(decoding: data, as: UTF8.self)) ?? 0
        }
        func waitForRead() async throws {
            let deadline = ContinuousClock.now + .seconds(1)
            while try await control("pending") == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try check(try await control("pending") > 0, "Preview never reached the delayed source")
        }
        let remote = try await MediaPreparer(preferences: PreparationPreferences(remuxCache: true)).prepare(
            ResolvedSource(url: remoteURL, needsPreparation: true))
        defer { remote.stop() }
        let remoteRanges = remote.readyRanges
        let remoteFrame = await remote.timelinePreview(at: 18)
        try check(hasRequestedFrameMarker(remoteFrame), "Distant HTTP source preview missed the requested frame")
        try check(remote.readyRanges == remoteRanges && !remote.isProducing, "HTTP preview produced a cache chunk")
        _ = try await control("block")
        let cancelled = Task { await remote.timelinePreview(at: 18) }
        try await waitForRead()
        let cancellationStart = ContinuousClock.now
        cancelled.cancel()
        try check(await cancelled.value == nil, "Cancelled preview returned a frame")
        try check(cancellationStart.duration(to: .now) < .seconds(1), "Preview cancellation waited for its helper timeout")
        _ = try await control("resume")
        _ = try await control("block")
        let stopped = Task { await remote.timelinePreview(at: 18) }
        try await waitForRead()
        let replacement = Task { await remote.timelinePreview(at: 19) }
        await Task.yield()
        let newest = Task { await remote.timelinePreview(at: 20) }
        await Task.yield()
        let stopStart = ContinuousClock.now
        remote.stop()
        await remote.waitForProducer()
        let stoppedFrame = await stopped.value
        let replacementFrame = await replacement.value
        let newestFrame = await newest.value
        try check(stoppedFrame == nil && replacementFrame == nil && newestFrame == nil,
                  "Stop accepted a superseded or in-flight preview")
        try check(stopStart.duration(to: .now) < .seconds(1), "Superseded previews stalled stop cleanup")
        let readsAfterStop = try await control("pending")
        try await Task.sleep(for: .milliseconds(30))
        try check(try await control("pending") == readsAfterStop, "A superseded preview started work after stop")
        _ = try await control("resume")
        try check(await remote.timelinePreview(at: 18) == nil, "Stop allowed a new HTTP preview")
        print("PASS distant HTTP preview, caller cancellation and stop without cache production")

        let sequentialSource = ResolvedSource(url: fixture.deletingLastPathComponent().appendingPathComponent("fixture.mkv"), needsPreparation: true)
        let sequential = try await MediaPreparer(preferences: PreparationPreferences(retainAll: true)).prepare(sequentialSource)
        defer { sequential.stop() }
        if sequential.url.pathExtension == "m3u8" {
            let first = await sequential.timelinePreview(at: 1)
            let later = await sequential.timelinePreview(at: 4)
            try check(first?.isEmpty == false && later?.isEmpty == false && first != later,
                      "Sequential prepared segment lookup lost the requested offset")
            print("PASS completed sequential HLS segments preserve requested thumbnail offsets")
        } else {
            store.configure(url: sequential.url)
            store.show(at: 4)
            try await wait { store.image != nil }
            print("PASS complete prepared file uses the native frame generator")
        }
        store.reset(); timeoutStore.reset()
    }
}
