import Foundation

/// End-to-end cost includes fetching, encoding and output validation, but not
/// time waiting behind another chunk. Smooth the samples to avoid reacting to
/// every remote connection's latency.
struct PreparationPacing {
    private(set) var secondsPerMediaSecond: Double?
    private(set) var largestChunkBytes: Int64 = 0
    private var deviation = 0.0

    var startupChunks: Int {
        guard let speed, speed < 2 else { return 1 }
        return speed >= 1.3 ? 2 : 3
    }

    func horizon(baseline: Double) -> Double {
        guard canBuildSurplus else { return baseline }
        // Bank a modest surplus for steady links and more when fetch or GPU times fluctuate.
        return baseline + min(baseline, 45) * min(2, 0.5 + 4 * deviation)
    }
    var canBuildSurplus: Bool { (secondsPerMediaSecond ?? 1) < 1 }
    var speed: Double? {
        guard let cost = secondsPerMediaSecond, cost > 0 else { return nil }
        let value = 1 / cost
        return value.isFinite ? value : nil
    }

    mutating func record(mediaSeconds: Double, elapsedSeconds: Double, bytes: Int64) {
        guard mediaSeconds > 0, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return }
        let sample = elapsedSeconds / mediaSeconds
        if let prior = secondsPerMediaSecond {
            deviation = 0.75 * deviation + 0.25 * abs(sample - prior)
        }
        secondsPerMediaSecond = secondsPerMediaSecond.map { $0 * 0.75 + sample * 0.25 } ?? sample
        largestChunkBytes = max(largestChunkBytes, bytes)
    }
}

/// A finite VOD timeline backed by regenerable chunks. Player requests drive
/// production; copy-remux recovery points can share a continuous decoder clock.
/// Independently restarted encoders retain explicit chunk discontinuities.
@MainActor
final class CachedHLS {
    nonisolated static let chunkSeconds = 6.0
    nonisolated static let minimumTail = 0.25
    let workspace: PreparationWorkspace
    let duration: Double
    let fragmented: Bool
    struct Rendition: Sendable {
        let prefix: String
        let label: String
        let language: String?
        let subtitle: Bool
        var codec: String? = nil
        var channels: Int? = nil
        var primary = false
    }
    private let renditions: [Rendition]
    private let maximumBytes: Int64
    private let workingBytes: Int64

    nonisolated static func normalizationInterval(bytesPerSecond: Double, maximumBytes: Int64) -> Double {
        // Keep raw 4:2:2 scratch near 256 MiB and leave space for playable output.
        let budget = min(Double(maximumBytes) / 2, 256 * 1024 * 1024)
        return [6.0, 3, 2].first { $0 * bytesPerSecond <= budget } ?? 1
    }
    // Snap absolute boundaries once. Rounding each clip duration independently accumulates A/V drift.
    nonisolated static func clipStarts(duration: Double, interval: Double = chunkSeconds, rate: Double? = nil) -> [Double] {
        var starts = [0.0]
        for index in 1..<max(1, Int(ceil(duration / interval))) {
            let time = Double(index) * interval
            let cut = rate.map { (time * $0).rounded() / $0 } ?? time
            if duration - cut < minimumTail { break }
            if cut > starts.last! { starts.append(cut) }
        }
        return starts
    }

    private let windowSeconds: Double
    private let generate: @Sendable (Int, Double, Double, URL) async throws -> (height: Int?, frameRate: Double?)
    private var jobs: [Int: Task<Void, Error>] = [:]
    private var generationQueue: [Int] = []
    private var activeGeneration: Int?
    private var prefetch: Task<Void, Never>?
    private var retryAfter: [Int: ContinuousClock.Instant] = [:]
    private var retained: [Int: Date] = [:]
    private var pins: [Int: Int] = [:]
    private var seekReservations: [UUID: [Int]] = [:]
    private var position = 0.0
    private var playing = false
    private(set) var pacing = PreparationPacing()
    // Favor upcoming video while retaining part of the configured window for rewinds.
    private var aheadSeconds: Double { windowSeconds * 0.75 }
    // Keep native read-ahead inside the producer's horizon, in six-second steps.
    var forwardBufferDuration: Double {
        let horizon = pacing.horizon(baseline: aheadSeconds)
        return min(horizon, max(6, floor(horizon / 6) * 6))
    }
    private var behindSeconds: Double { windowSeconds * 0.25 }
    private var productionReserve: Int64 {
        // Fragment inspection can temporarily need a second copy. Keep enough
        // space for a chunk like the largest one observed, including its files.
        let observed = min(maximumBytes / 2, pacing.largestChunkBytes) * 2
        return min(maximumBytes, workingBytes + min(maximumBytes / 2, max(24 * 1024 * 1024, observed)))
    }
    private var stopped = false
    private var productionCancelled = false
    var onActivity: ((Bool) -> Void)?
    var onFailure: ((PreparationFailure) -> Void)?
    var onReadyRangesChanged: (() -> Void)?
    var readyRanges: [SeekRange] {
        SeekRange.merged(retained.keys.map { SeekRange(start: starts[$0], end: starts[$0] + length($0)) })
    }
    private(set) var videoHeight: Int?
    private(set) var videoFrameRate: Double?
    private let starts: [Double]
    private var masterPlaylist: (header: String, variants: [String])?
    private var peakBandwidth = 1
    var count: Int { starts.count }

    init(workspace: PreparationWorkspace, duration: Double, fragmented: Bool,
         preferences: PreparationPreferences, starts: [Double]? = nil, renditions: [Rendition] = [], continuous: Bool = false, externalAudio: Bool = false,
         workingBytes: Int64 = 0,
         generate: @escaping @Sendable (Int, Double, Double, URL) async throws -> (height: Int?, frameRate: Double?)) throws {
        self.workspace = workspace; self.duration = duration; self.fragmented = fragmented
        self.renditions = renditions
        self.workingBytes = workingBytes
        if let starts {
            guard starts.first == 0, starts.count <= 100_000,
                  starts.allSatisfy({ $0.isFinite && $0 >= 0 && $0 < duration }),
                  zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }) else { throw PreparationFailure.unsupported }
            self.starts = starts
        } else {
            self.starts = Self.clipStarts(duration: duration)
        }
        maximumBytes = preferences.maximumBytes; windowSeconds = preferences.windowSeconds
        self.generate = generate
        let target = Int(ceil(max(Self.chunkSeconds, (0..<count).map { length($0) }.max() ?? Self.chunkSeconds)))
        var playlist = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:0\n"
        for index in 0..<count {
            if index > 0 && !continuous { playlist += "#EXT-X-DISCONTINUITY\n" }
            if fragmented { playlist += "#EXT-X-MAP:URI=\"\(initName(index))\"\n" }
            playlist += String(format: "#EXTINF:%.6f,\n", locale: Locale(identifier: "en_US_POSIX"), length(index))
            playlist += segmentName(index) + "\n"
        }
        playlist += "#EXT-X-ENDLIST\n"
        let mainName = renditions.isEmpty ? "media.m3u8" : "stream_0.m3u8"
        try Data(playlist.utf8).write(to: workspace.directory.appendingPathComponent(mainName), options: .atomic)
        if !renditions.isEmpty {
            func quoted(_ value: String) -> String {
                String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "\"" && $0 != "\\" }.prefix(100))
            }
            var master = "#EXTM3U\n#EXT-X-VERSION:7\n"
            let audio = renditions.contains { !$0.subtitle }
            let subtitles = renditions.contains { $0.subtitle }
            if audio && !externalAudio { master += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Original\",DEFAULT=YES,AUTOSELECT=YES\n" }
            for rendition in renditions {
                var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MEDIA-SEQUENCE:0\n"
                for index in 0..<count {
                    if index > 0 && !continuous { text += "#EXT-X-DISCONTINUITY\n" }
                    if !rendition.subtitle { text += "#EXT-X-MAP:URI=\"\(rendition.prefix)-\(initName(index))\"\n" }
                    text += String(format: "#EXTINF:%.6f,\n", locale: Locale(identifier: "en_US_POSIX"), length(index))
                    text += rendition.prefix + "-" + String(format: "segment%06d.%@\n", index, rendition.subtitle ? "vtt" : "m4s")
                }
                text += "#EXT-X-ENDLIST\n"
                try Data(text.utf8).write(to: workspace.directory.appendingPathComponent(rendition.prefix + ".m3u8"), options: .atomic)
                let kind = rendition.subtitle ? "SUBTITLES" : "AUDIO"
                let group = rendition.subtitle ? "subtitles" : (rendition.codec.map { "audio-" + $0 + "-" + String(rendition.channels ?? 2) } ?? "audio")
                master += "#EXT-X-MEDIA:TYPE=\(kind),GROUP-ID=\"\(group)\",NAME=\"\(quoted(rendition.label))\",DEFAULT=\(rendition.primary ? "YES" : "NO"),AUTOSELECT=YES"
                if let channels = rendition.channels, !rendition.subtitle { master += ",CHANNELS=\"\(channels)\"" }
                if let language = rendition.language { master += ",LANGUAGE=\"\(quoted(language))\"" }
                master += ",URI=\"\(rendition.prefix).m3u8\"\n"
            }
            let subtitleAttribute = subtitles ? ",SUBTITLES=\"subtitles\"" : ""
            let audioGroups = externalAudio ? renditions.filter { !$0.subtitle }.map { "audio-" + ($0.codec ?? "aac") + "-" + String($0.channels ?? 2) } : (audio ? ["audio"] : [])
            let variants = audioGroups.isEmpty ? [subtitleAttribute + "\nstream_0.m3u8\n"] : audioGroups.map { ",AUDIO=\"\($0)\"" + subtitleAttribute + "\nstream_0.m3u8\n" }
            masterPlaylist = (master, variants)
            try writeMasterPlaylist()
        }
    }

    private func writeMasterPlaylist() throws {
        guard let masterPlaylist else { return }
        let text = masterPlaylist.header + masterPlaylist.variants.map { "#EXT-X-STREAM-INF:BANDWIDTH=\(peakBandwidth)" + $0 }.joined()
        try Data(text.utf8).write(to: workspace.directory.appendingPathComponent("media.m3u8"), options: .atomic)
    }

    private func recordBandwidth(_ index: Int) throws {
        guard masterPlaylist != nil else { return }
        let files = [segmentName(index)] + renditions.filter { !$0.subtitle }.map { $0.prefix + "-" + segmentName(index) }
        let bytes = try files.reduce(0.0) { total, file in
            let attributes = try FileManager.default.attributesOfItem(atPath: directory(index).appendingPathComponent(file).path)
            return total + ((attributes[.size] as? NSNumber)?.doubleValue ?? 0)
        }
        // Warm-up finishes before publication. Advertise measured media bytes,
        // including alternate audio, rather than a fixed 50 Mbit/s placeholder.
        let measured = Int(min(1_000_000_000, ceil(bytes * 8 / length(index) * 1.1)))
        if measured > peakBandwidth { peakBandwidth = measured; try writeMasterPlaylist() }
    }

    deinit { prefetch?.cancel(); for job in jobs.values { job.cancel() } }

    private func length(_ index: Int) -> Double {
        (index == count - 1 ? duration : starts[index + 1]) - starts[index]
    }
    private func directory(_ index: Int) -> URL { workspace.directory.appendingPathComponent("chunk\(index)", isDirectory: true) }
    private func segmentName(_ index: Int) -> String { String(format: "segment%06d.%@", index, fragmented ? "m4s" : "ts") }
    private func initName(_ index: Int) -> String { String(format: "init%06d.mp4", index) }

    private func index(for name: String) -> Int? {
        if let dash = name.firstIndex(of: "-") {
            let prefix = String(name[..<dash]), suffix = String(name[name.index(after: dash)...])
            guard let rendition = renditions.first(where: { $0.prefix == prefix }) else { return nil }
            if rendition.subtitle {
                guard suffix.hasPrefix("segment"), suffix.hasSuffix(".vtt"),
                      let index = Int(suffix.dropFirst(7).dropLast(4)), (0..<count).contains(index),
                      suffix == String(format: "segment%06d.vtt", index) else { return nil }
                return index
            }
            return index(for: suffix)
        }
        let digits: Substring
        if name.hasPrefix("segment"), name.hasSuffix(fragmented ? ".m4s" : ".ts") {
            digits = name.dropFirst(7).dropLast(fragmented ? 4 : 3)
        } else if fragmented, name.hasPrefix("init"), name.hasSuffix(".mp4") {
            digits = name.dropFirst(4).dropLast(4)
        } else { return nil }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let index = Int(digits), (0..<count).contains(index),
              name == segmentName(index) || name == initName(index) else { return nil }
        return index
    }

    /// Read only an already retained chunk; preview requests must never produce media.
    func timelinePreviewInput(at seconds: Double) -> (files: [URL], offset: Double)? {
        guard !stopped, seconds.isFinite, seconds >= 0, seconds < duration else { return nil }
        let index = chunkIndex(at: seconds)
        guard retained[index] != nil else { return nil }
        pins[index, default: 0] += 1
        let names = (fragmented ? [initName(index)] : []) + [segmentName(index)]
        return (names.map { directory(index).appendingPathComponent($0) }, seconds - starts[index])
    }

    /// The HTTP server holds a pin until its file descriptor has been closed.
    func resource(_ name: String) async throws -> URL {
        guard !stopped else { throw CancellationError() }
        guard let index = index(for: name) else { throw MediaResourceFailure.notFound }
        pins[index, default: 0] += 1
        do {
            try await withTaskCancellationHandler {
                try await ensure(index)
            } onCancel: {
                Task { @MainActor in
                    if self.pins[index] == 1 { self.jobs[index]?.cancel() }
                }
            }
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            retained[index] = Date()
            return directory(index).appendingPathComponent(name)
        } catch {
            unpin(index)
            throw error
        }
    }

    func release(_ resource: URL) {
        if let index = index(for: resource.lastPathComponent) { unpin(index) }
        prune()
    }

    private func unpin(_ index: Int) {
        let count = (pins[index] ?? 1) - 1
        if count > 0 { pins[index] = count } else { pins.removeValue(forKey: index) }
    }

    func warmUp(at seconds: Double = 0, adaptive: Bool = false) async throws {
        // Native VOD inspection needs the opening chunk; a replacement also
        // needs its seek target before handoff. Skip the intervening chunks.
        try await ensure(0)
        if seconds.isFinite, seconds > 0 {
            let target = clampedTarget(seconds)
            position = target
            for index in chunksCovering(target) { try await ensure(index) }
        } else if adaptive {
            // Re-evaluate after each clip so model startup alone cannot force a long preroll.
            var index = 1
            while index < min(count, pacing.startupChunks), starts[index] < aheadSeconds,
                  (try? workspace.checkSize(maximumBytes - productionReserve)) != nil {
                try await ensure(index)
                index += 1
            }
        }
    }

    private func clampedTarget(_ seconds: Double) -> Double { min(seconds, max(0, duration - 0.1)) }

    /// A seek near the end of a chunk must not hand off a fraction of the
    /// six-second buffer, so the range extends into adjacent chunks as needed.
    private func chunksCovering(_ target: Double) -> ClosedRange<Int> {
        let first = chunkIndex(at: target)
        var last = first
        while starts[last] + length(last) < min(duration, target + Self.chunkSeconds), last + 1 < count { last += 1 }
        return first...last
    }

    func prepareSeek(at seconds: Double) async throws {
        guard seconds.isFinite, seconds >= 0 else { return }
        let indices = Array(chunksCovering(clampedTarget(seconds)))
        // Protect target jobs before cancelling unrelated speculation, even
        // when the target was already being prefetched.
        indices.forEach { pins[$0, default: 0] += 1 }
        let reservation = UUID()
        seekReservations[reservation] = indices
        defer {
            seekReservations.removeValue(forKey: reservation)
            indices.forEach { unpin($0) }
        }
        updatePosition(seconds, playing: false)
        try await withTaskCancellationHandler {
            for index in indices {
                try Task.checkCancellation()
                try await ensure(index)
                try Task.checkCancellation()
            }
        } onCancel: {
            Task { @MainActor in
                guard self.seekReservations[reservation] != nil else { return }
                for index in indices where self.pins[index] == 1 { self.jobs[index]?.cancel() }
            }
        }
    }

    /// A single muxer retains the workspace lease. A seek may overtake queued
    /// old-position HTTP work without failing those clients or interrupting the
    /// running helper; FIFO order resumes when the target is ready.
    private func acquireGeneration(_ index: Int) async throws {
        while true {
            try Task.checkCancellation()
            guard !stopped, !productionCancelled else { throw CancellationError() }
            let requested = Set(seekReservations.values.flatMap { $0 })
            let next = generationQueue.first { requested.isEmpty || requested.contains($0) }
            if activeGeneration == nil, next == index { activeGeneration = index; return }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func ensure(_ index: Int, speculative: Bool = false) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if retained[index] != nil { return }
        guard !productionCancelled else { throw CancellationError() }
        // Pause cancels speculative jobs. A later request for that segment must
        // wait for the cancelled job to leave the map and then generate again.
        while let job = jobs[index] {
            do {
                try await job.value
                return
            } catch is CancellationError {
                try Task.checkCancellation()
                if jobs[index] == job { jobs[index] = nil }
            }
        }
        generationQueue.append(index)
        let workspace = workspace
        let generate = generate
        let directory = directory(index)
        let start = starts[index]
        let length = length(index)
        let job = Task { [weak self] in
            defer {
                if self?.activeGeneration == index { self?.activeGeneration = nil }
                self?.generationQueue.removeAll { $0 == index }
                self?.jobs.removeValue(forKey: index)
                self?.onActivity?(!(self?.jobs.isEmpty ?? true))
                self?.schedulePrefetch()
            }
            guard let self else { throw CancellationError() }
            try await self.acquireGeneration(index)
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled],
                                                                 reason: "Preparing requested video")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                // Preserve the lease until the helper has been terminated/reaped.
                self.prune(toBudget: true, reserving: self.productionReserve)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let started = ContinuousClock.now
                let output: (height: Int?, frameRate: Double?)
                do {
                    output = try await generate(index, start, length, directory)
                } catch let error as URLError where Self.transient(error) {
                    try Task.checkCancellation()
                    guard !speculative || self.pins[index] != nil else { throw error }
                    try FileManager.default.removeItem(at: directory)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try await Task.sleep(for: .milliseconds(200))
                    output = try await generate(index, start, length, directory)
                }
                self.retryAfter[index] = nil
                try self.recordBandwidth(index)
                self.videoHeight = output.height; self.videoFrameRate = output.frameRate
                try Task.checkCancellation()
                self.retained[index] = Date()
                self.pacing.record(mediaSeconds: length, elapsedSeconds: started.duration(to: .now).timeInterval,
                                   bytes: try PreparationWorkspace.size(of: directory))
                self.prune(toBudget: true, protecting: index)
                try workspace.checkSize(self.maximumBytes)
                self.onReadyRangesChanged?()
            } catch {
                try? FileManager.default.removeItem(at: directory)
                self.retained.removeValue(forKey: index)
                if speculative, self.pins[index] == nil,
                   let network = error as? URLError, Self.transient(network) {
                    self.retryAfter[index] = .now + .seconds(2)
                } else if !(error is CancellationError), !self.stopped, !Task.isCancelled {
                    self.productionCancelled = true
                    let failure = (error as? PreparationFailure) ?? (error as? RemuxIndexFailure)?.preparationFailure ?? .failed
                    self.onFailure?(failure)
                }
                throw error
            }
        }
        jobs[index] = job; onActivity?(true)
        try await job.value
    }

    private static func transient(_ error: URLError) -> Bool {
        [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet,
         .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }

    func updatePosition(_ seconds: Double, playing: Bool = false) {
        guard !stopped, !productionCancelled, seconds.isFinite, seconds >= 0 else { return }
        position = min(seconds, duration)
        self.playing = playing
        prune()
        if !playing {
            // A paused player can request its own buffer, but we do not keep
            // filling the configured look-ahead on its behalf.
            prefetch?.cancel()
            for (index, job) in jobs where pins[index] == nil { job.cancel() }
            return
        }
        schedulePrefetch()
    }

    // Encode just the next clip while the current one is muxed and validated.
    func canOverlap(_ next: Int) -> Bool {
        playing && !stopped && !productionCancelled && seekReservations.isEmpty
            && next < count && retained[next] == nil && next >= chunkIndex(at: position)
            && next <= chunkIndex(at: position + pacing.horizon(baseline: aheadSeconds))
            && generationQueue.dropFirst().allSatisfy { $0 == next }
            && (try? workspace.checkSize(maximumBytes - productionReserve)) != nil
    }

    private func schedulePrefetch() {
        guard playing, !stopped, !productionCancelled, jobs.isEmpty, prefetch == nil else { return }
        let first = chunkIndex(at: position)
        let last = chunkIndex(at: position + pacing.horizon(baseline: aheadSeconds))
        guard let next = (first...last).first(where: { retained[$0] == nil }) else { return }
        if let retry = retryAfter[next], ContinuousClock.now < retry { return }
        // Speculation must not evict the buffer it just built to make room for
        // more speculation. HTTP demand can still prune and use the full budget.
        guard (try? workspace.checkSize(maximumBytes - productionReserve)) != nil else { return }
        prefetch = Task { [weak self] in
            guard let self else { return }
            defer { self.prefetch = nil; self.schedulePrefetch() }
            guard !Task.isCancelled, self.playing else { return }
            _ = try? await self.ensure(next, speculative: true)
        }
    }

    private func chunkIndex(at seconds: Double) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= seconds { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    private func prune(toBudget: Bool = false, protecting protected: Int? = nil, reserving reserve: Int64 = 0) {
        let low = max(0, position - behindSeconds)
        let now = Date()
        // Keep recently advertised chunks briefly, including AVPlayer prefetch.
        // Active HTTP clients are pinned regardless of age or playback position.
        for (index, used) in retained where pins[index] == nil && jobs[index] == nil && index != protected {
            let start = starts[index]
            // Keep surplus ahead even if the next timing sample is slower.
            // Discarding it at the old time-window edge would undo prefetch.
            if start + length(index) < low, now.timeIntervalSince(used) >= 15 {
                remove(index)
            }
        }
        if toBudget {
            // Favor the immediate playback window over speculative distant
            // chunks. Played chunks go first, then the farthest future chunks.
            let candidates = retained.keys.sorted { lhs, rhs in
                let leftBehind = starts[lhs] + length(lhs) <= position
                let rightBehind = starts[rhs] + length(rhs) <= position
                if leftBehind != rightBehind { return leftBehind }
                return leftBehind ? starts[lhs] < starts[rhs] : starts[lhs] > starts[rhs]
            }
            for index in candidates
                where pins[index] == nil && jobs[index] == nil && index != protected {
                if (try? workspace.checkSize(maximumBytes - reserve)) != nil { break }
                remove(index)
            }
        }
    }

    private func remove(_ index: Int) {
        try? FileManager.default.removeItem(at: directory(index))
        retained.removeValue(forKey: index)
        onReadyRangesChanged?()
    }

    func cancelProduction() {
        productionCancelled = true; onFailure = nil
        prefetch?.cancel()
        for job in jobs.values { job.cancel() }
    }
    func stop() { stopped = true; onReadyRangesChanged = nil; cancelProduction() }
    func waitForJobs() async {
        let pending = Array(jobs.values)
        for job in pending { _ = try? await job.value }
    }
}
