#if SWIFT_PACKAGE
#if DEBUG
@testable import AirThrowCore
#else
import AirThrowCore
#endif
#endif
import AVFoundation
import Metal
import VideoToolbox
import Foundation

@main @MainActor struct NativePreparationChecks {
    nonisolated static func check(_ value: Bool, _ message: String) throws {
        if !value { throw AppFailure(.playbackFailed, message) }
    }
    #if DEBUG
    @MainActor final class Heartbeat {
        var count = 0
        nonisolated func probe() throws {
            let response = DispatchSemaphore(value: 0)
            Task { @MainActor in
                MainActor.preconditionIsolated()
                self.count += 1
                response.signal()
            }
            // A deadlock guard, not a rendering-speed requirement. This callback
            // is synchronous inside the encoder, so MainActor must be independent.
            guard response.wait(timeout: .now() + 10) == .success else {
                throw AppFailure(.playbackFailed, "MainActor blocked by native frame processing")
            }
        }
    }
    #endif
    #if DEBUG
    // Virtual GPUs may open a session but fail the first frame. Probe without the app's pipeline.
    @NativeVideoExecutor static func probeScaler() async throws {
        guard #available(macOS 26, *), MTLCreateSystemDefaultDevice() != nil else {
            print("metal=false\nready=false")
            return
        }
        print("metal=true")
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else {
            print("ready=false")
            return
        }
        let processor = VTFrameProcessor()
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: 960, frameHeight: 540, scaleFactor: 2)
        let input = try SuperResolutionEncoder.pool(attributes: config.sourcePixelBufferAttributes, width: 960, height: 540)
        let output = try SuperResolutionEncoder.pool(attributes: config.destinationPixelBufferAttributes, width: 1920, height: 1080)
        guard let source = try await VTFrameProcessorFrame(buffer: SuperResolutionEncoder.allocate(input), presentationTimeStamp: .zero),
              let destination = try await VTFrameProcessorFrame(buffer: SuperResolutionEncoder.allocate(output), presentationTimeStamp: .zero)
        else { throw PreparationFailure.failed }
        try processor.startSession(configuration: config)
        defer { processor.endSession() }
        do {
            try await processor.process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: source, destinationFrame: destination))
            print("ready=true")
        } catch {
            let failure = error as NSError
            print("ready=false\nscaler_error=\(failure.domain) \(failure.code)")
        }
    }
    #endif
    static func main() async {
        do { try await run() } catch { print("FAIL native preparation: \(error)"); exit(1) }
    }
    static func run() async throws {
        #if DEBUG
        if CommandLine.arguments.contains("--probe-scaler") { try await probeScaler(); return }
        #endif
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let base = URL(string: CommandLine.arguments[2])!
        var environment = ProcessInfo.processInfo.environment
        environment["AIRTHROW_MEDIA_HOST"] = "127.0.0.1"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 3
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        func get(_ url: URL, range: String? = nil, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
            request.httpMethod = method
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            let (data, response) = try await session.data(for: request)
            return (data, response as! HTTPURLResponse)
        }
        #if DEBUG
        let now = Date()
        func expiry(_ policy: String, age: Int) -> Date? {
            let response = HTTPURLResponse(url: base, statusCode: 200, httpVersion: nil,
                headerFields: ["Cache-Control": policy, "Age": String(age)])!
            return HTTPRelayStream.expiry(response, now: now)
        }
        try check(expiry("public, max-age=10", age: 8) == now.addingTimeInterval(2)
                  && expiry("max-age=10", age: 10) == nil && expiry("no-store, max-age=10", age: 0) == nil
                  && expiry("max-age=0", age: 0) == nil, "Segment freshness ignored HTTP policy")
        #endif
        let refresh = try await HTTPMediaRelay.start(source: base.appendingPathComponent("refresh.m3u8"),
            host: "127.0.0.1", readAheadBytes: 8 * 1024 * 1024)
        for expected in ["first", "live"] {
            let root = refresh.url!
            let (manifest, _) = try await get(root)
            let name = String(decoding: manifest, as: UTF8.self).split(separator: "\n").first { !$0.hasPrefix("#") }!
            for _ in 0..<2 {
                let (data, _) = try await get(URL(string: String(name), relativeTo: root)!)
                try check(data == Data(expected.utf8), "Stale VOD segment after live refresh")
            }
        }
        refresh.stop()
        // Coalesced overlapping readers and distant seeks share bounded range data.
        try await HLSVideoEvidence.$discovery.withValue(.init()) {
            let url = base.appendingPathComponent("master.m3u8")
            _ = try await SourceResolver(environment: [:]).candidates(for: url)
            let sample = await HLSVideoEvidence.inspectTransportVideo(at: url)
            try check(sample?.delivery == .hls, "Discovery reuse lost the HLS classification")
        }
        let relay = try await HTTPMediaRelay.start(source: base.appendingPathComponent("bytes.bin"), host: "127.0.0.1", readAheadBytes: 8 * 1024 * 1024)
        do {
            let url = relay.url!
            let head = try await get(url, method: "HEAD")
            try check(head.0.isEmpty && head.1.expectedContentLength == 4 * 1024 * 1024, "Cached HEAD length")
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Reads above the metadata-probe limit exercise shared media blocks.
                for start in [0, 0, 100, 2_000_000, 3_000_000, 700_000, 1_000_000, 0] {
                    group.addTask {
                        let (data, response) = try await get(url, range: "bytes=\(start)-\(start + 131071)")
                        try check(response.statusCode == 206 && data == Data((start..<start + 131072).map { UInt8($0 % 251) }), "Range corruption or concurrent reader cancellation")
                    }
                }
                try await group.waitForAll()
            }
            let invalid = try await get(url, range: "bytes=9000000-")
            try check(invalid.1.statusCode == 416, "Invalid cache range")
            let suffix = try await get(url, range: "bytes=-32")
            let tailStart = 4_194_304 - 32
            let expectedTail = Data((tailStart..<4_194_304).map { UInt8($0 % 251) })
            try check(suffix.0 == expectedTail, "Suffix range")
            print("PASS shared range cache: concurrent consumers, seeks, suffix, HEAD, invalid range")
        } catch { relay.stop(); throw error }
        relay.stop()
        for name in ["uncached.bin", "changed.bin"] {
            let testRelay = try await HTTPMediaRelay.start(source: base.appendingPathComponent(name), host: "127.0.0.1", readAheadBytes: 8 * 1024 * 1024)
            do {
                let response = try await get(testRelay.url!, range: "bytes=0-65535")
                try check(response.1.statusCode == (name == "changed.bin" ? 502 : 206), "Changed source or streaming fallback")
                if name == "uncached.bin" {
                    try check(response.0 == Data((0..<65536).map { UInt8($0 % 251) }), "Streaming fallback bytes")
                    let large = try await get(testRelay.url!, range: "bytes=123-1200000")
                    try check(large.1.statusCode == 206 && large.0 == Data((123...1200000).map { UInt8($0 % 251) }),
                              "Unvalidated response changed across block boundaries")
                }
            } catch { testRelay.stop(); throw error }
            testRelay.stop()
        }
        print("PASS validator change rejection and no-validator streaming fallback")
        guard #available(macOS 26, *) else { return }
        #if DEBUG
        let nativeHeartbeat = Heartbeat()
        let nativeOutput = folder.appendingPathComponent("heartbeat-native.mp4")
        let nativeLayout = SuperResolutionLayout(backend: .lanczos, scale: 1, inputWidth: 1920,
            inputHeight: 1080, outputWidth: 1920, outputHeight: 1080)
        let encoder = try await NativeGPUVideoEncoder(layout: nativeLayout, noiseReduction: .gpu)
        let native = try await encoder.export(input: folder.appendingPathComponent("cleanup.mp4"),
            output: nativeOutput, start: 0, length: 6, rate: 30, reorder: 3,
            monitor: { try nativeHeartbeat.probe() })
        try check(native.frames == 180 && native.hardwareDecodedFrames == 180 && native.metalPasses > 0,
                  "Responsiveness regression bypassed compressed-input GPU processing")
        try check(nativeHeartbeat.count > 0, "MainActor heartbeat never ran during native processing")
        print("PASS compressed GPU MainActor heartbeat: \(nativeHeartbeat.count) probes, \(native.frames) frames")
        if TemporalNoiseFilterSupport.unavailableReason == nil {
            let temporal = try await NativeGPUVideoEncoder(layout: nativeLayout, noiseReduction: .appleTemporal)
            let result = try await temporal.export(input: folder.appendingPathComponent("cleanup.mp4"),
                output: folder.appendingPathComponent("heartbeat-temporal.mp4"), start: 0, length: 1,
                rate: 30, reorder: 3, monitor: {})
            try check(result.frames == 30 && result.hardwareDecodedFrames > result.frames,
                      "Temporal references must cross a cut without extending output")
        }
        let rawHeartbeat = Heartbeat()
        let rawLayout = SuperResolutionLayout(backend: .lanczos, scale: 2, inputWidth: 960,
            inputHeight: 540, outputWidth: 1920, outputHeight: 1080)
        try await SuperResolutionEncoder.export(input: folder.appendingPathComponent("heartbeat.mov"),
            output: folder.appendingPathComponent("heartbeat-normalized.mp4"), layout: rawLayout,
            seconds: 60, noiseReduction: .gpu, monitor: { try rawHeartbeat.probe() })
        try check(rawHeartbeat.count > 0, "MainActor heartbeat never ran during normalized processing")
        print("PASS normalized GPU MainActor heartbeat: \(rawHeartbeat.count) probes")
        #else
        print("SKIP native MainActor regression: requires a Debug check binary")
        #endif
        for (name, enhancement, backend, remote, cached) in [
            ("cleanup", VideoEnhancement.cleanup1080, VideoUpscaler.lowLatency, false, false),
            ("cleanup", .cleanup1080, .standard, false, true),
            ("cleanup", .cleanup1080, .lowLatency, true, false),
            ("cleanup-fractional", .cleanup1080, .lowLatency, false, false),
            ("ai", .upscale1080, .lowLatency, false, false),
            ("ai", .upscale1080, .lowLatency, true, true),
            ("timeline", .upscale1080, .lowLatency, true, false),
            ("timeline", .upscale1080, .lowLatency, true, true),
            ("remux", .original, .automatic, true, false),
            ("audio", .original, .automatic, true, false),
            ("convert", .original, .automatic, true, false)
        ] {
            let ext = name == "timeline" ? "m3u8" : ["remux", "audio", "convert"].contains(name) ? "mkv" : "mp4"
            let input = remote ? base.appendingPathComponent("\(name).\(ext)") : folder.appendingPathComponent("\(name).\(ext)")
            let gpuFallback = enhancement == .upscale1080 && environment["CI_SCALER_READY"] == "false"
            if gpuFallback { print("CHECK \(name) using GPU cleanup and Lanczos without AI") }
            let source = ResolvedSource(url: input, needsDelivery: true, delivery: ext == "m3u8" ? .hls : .file, conversionPolicy: .allowVideo)
                .withEnhancement(gpuFallback ? .cleanup1080 : enhancement, upscaler: gpuFallback ? .lanczos : backend)
            let began = Date()
            let prepared = try await MediaPreparer(environment: environment, preferences: PreparationPreferences(noiseReduction: name == "cleanup" && !remote && !cached ? .automatic : .gpu))
                .prepare(source, mode: cached ? .progressiveHLS : .completeFile)
            do {
                try check(prepared.usesBoundedCache == cached, "Native output cache policy")
                let label = "\(name)-\(remote ? "remote" : "local")-\(cached ? "cached" : "complete")"
                if cached {
                    if name == "timeline" {
                        let frames = prepared.nativeProcessingDiagnostics?.frames ?? 0
                        try check([180, 360, 540].contains(frames), "HLS startup exceeded the adaptive window")
                        try await prepared.prepareSeek(at: 24)
                        let ranges = prepared.readyRanges ?? []
                        try check(ranges.count == 2 && ranges[0].end == Double(frames) / 30 && ranges[1].start == 24,
                                  "Distant HLS seek prepared intervening media")
                    }
                    let (manifest, _) = try await get(prepared.url)
                    let names = String(decoding: manifest, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("#") }
                    for (index, name) in names.enumerated() {
                        prepared.updatePlaybackPosition(Double(index) * 6)
                        let (data, response) = try await get(URL(string: String(name), relativeTo: prepared.url)!)
                        try check(response.statusCode == 200, "Native chunk request")
                        try data.write(to: folder.appendingPathComponent("\(label)-\(index).ts"))
                    }
                } else {
                    let (data, response) = try await get(prepared.url)
                    try check(response.statusCode == 200, "Native output response")
                    try data.write(to: folder.appendingPathComponent("\(label).mp4"))
                }
                if name.hasPrefix("cleanup") || name == "ai" {
                    let stats = prepared.nativeProcessingDiagnostics!
                    try check(stats.frames > 0 && stats.hardwareDecodedFrames == stats.frames, "Hardware decoder was bypassed")
                    // Rolling requests above are paused. Only complete exports can speculate without playback.
                    if cached {
                        try check(stats.prefetchedClipsDuringProcessing == 0, "Paused preparation fetched speculative input")
                    } else {
                        try check(stats.prefetchedClipsDuringProcessing > 0, "Input fetch did not overlap native processing")
                    }
                    if name.hasPrefix("cleanup") { try check(stats.metalPasses > 0, "Cleanup did not execute Metal kernels") }
                    print("METRICS \(label) \(String(decoding: try JSONEncoder().encode(stats), as: UTF8.self)) elapsed=\(Date().timeIntervalSince(began))")
                }
                print("PASS \(label) path=\(prepared.playbackPath)")
            } catch { prepared.stop(); await prepared.waitForProducer(); throw error }
            prepared.stop(); await prepared.waitForProducer()
        }
        let source = ResolvedSource(url: folder.appendingPathComponent("cleanup.mp4"), delivery: .file, conversionPolicy: .allowVideo)
            .withEnhancement(.upscale1080, upscaler: .lowLatency)
        do {
            let result = try await MediaPreparer(environment: environment).prepare(source, mode: .completeFile)
            result.stop(); await result.waitForProducer(); throw AppFailure(.playbackFailed, "AI 1x was accepted")
        } catch let error as AppFailure { try check(error.code == .unsupportedOperation, "AI 1x rejection") }
        let cancelled = Task { try await MediaPreparer(environment: environment).prepare(source.withEnhancement(.cleanup1080), mode: .completeFile) }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw AppFailure(.playbackFailed, "Cancellation ignored") } catch is CancellationError { }
        let inFlight = Task { try await MediaPreparer(environment: environment)
            .prepare(source.withEnhancement(.cleanup1080), mode: .completeFile) }
        try await Task.sleep(for: .milliseconds(250))
        inFlight.cancel()
        do {
            let result = try await inFlight.value
            result.stop(); await result.waitForProducer()
            throw AppFailure(.playbackFailed, "In-flight cancellation ignored")
        } catch is CancellationError { }
        print("PASS AI 1x rejection, immediate and in-flight cancellation")
    }
}
