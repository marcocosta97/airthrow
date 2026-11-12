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
            try check(await prepared.timelinePreview(at: 18) == nil, "Preview generated an unprepared chunk")
            try check(prepared.readyRanges == ranges, "Preview changed prepared ranges")
            print("PASS single retained prepared segment thumbnail without cache production: \(filename)")
            prepared.stop()
        }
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
