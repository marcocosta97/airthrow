import AVFoundation
import Combine
import ImageIO
#if SWIFT_PACKAGE
import AirThrowCore
#endif

/// Optional, item-scoped previews never touch the player's asset or seek state.
@MainActor
final class TimelinePreviewStore: ObservableObject {
    static let enabledPreferenceKey = "showTimelineThumbnails"
    var isEnabled = true {
        didSet {
            guard !isEnabled else { return }
            hide()
            frames.removeAll()
            order.removeAll()
        }
    }
    @Published private(set) var image: CGImage?
    private var frames: [Int: CGImage] = [:]
    private var order: [Int] = []
    private var requested: Int?
    private var requestID = UUID()
    private var task: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var generate: (@MainActor (Double) async -> CGImage?)?
    private var cancelGeneration: (@MainActor () -> Void)?
    private let capacity: Int
    private let debounce: Duration
    private let timeout: Duration

    init(capacity: Int = 24, debounce: Duration = .milliseconds(120), timeout: Duration = .seconds(2)) {
        self.capacity = max(1, capacity)
        self.debounce = debounce
        self.timeout = timeout
    }

    var cachedFrameCount: Int { frames.count }

    func configure(generate: @escaping @MainActor (Double) async -> CGImage?, cancel: @escaping @MainActor () -> Void = {}) {
        reset()
        self.generate = generate
        cancelGeneration = cancel
    }

    func configure(url: URL) {
        // A separate asset makes cancellation independent of AVPlayer loading.
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 180)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        configure(generate: { seconds in
            await withCheckedContinuation { continuation in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: seconds, preferredTimescale: 600))]) {
                    _, image, _, result, _ in
                    continuation.resume(returning: result == .succeeded ? image : nil)
                }
            }
        }, cancel: {
            generator.cancelAllCGImageGeneration()
        })
    }

    func configure(prepared: PreparedMedia) {
        configure(generate: { [weak prepared] seconds in
            guard let data = await prepared?.timelinePreview(at: seconds) else { return nil }
            return await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil as CGImage? }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
        })
    }

    func reset() {
        hide()
        generate = nil
        cancelGeneration = nil
        frames.removeAll()
        order.removeAll()
    }

    func hide() {
        requestID = UUID()
        task?.cancel(); task = nil
        deadline?.cancel(); deadline = nil
        cancelGeneration?()
        requested = nil
        image = nil
    }

    func show(at seconds: Double?) {
        guard isEnabled, let seconds, seconds.isFinite, seconds >= 0, seconds < Double(Int.max), let generate else { hide(); return }
        let bucket = Int(seconds.rounded(.down))
        guard requested != bucket else { return }
        hide()
        requested = bucket
        if let cached = frames[bucket] {
            order.removeAll { $0 == bucket }; order.append(bucket)
            image = cached
            return
        }
        let id = requestID
        task = Task { [weak self, debounce] in
            do { try await Task.sleep(for: debounce) } catch { return }
            guard let self, self.requestID == id else { return }
            self.deadline = Task { [weak self, timeout] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, self.requestID == id else { return }
                self.hide()
                // Do not retry an unavailable frame on every pointer event.
                self.requested = bucket
            }
            let frame = await generate(Double(bucket))
            guard !Task.isCancelled, self.requestID == id else { return }
            self.deadline?.cancel(); self.deadline = nil
            self.task = nil
            guard let frame else { return }
            self.frames[bucket] = frame
            self.order.append(bucket)
            while self.order.count > self.capacity { self.frames.removeValue(forKey: self.order.removeFirst()) }
            self.image = frame
        }
    }
}
