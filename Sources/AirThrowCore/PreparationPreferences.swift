import Foundation

public enum CleanupNoiseReduction: String, CaseIterable, Sendable {
    case automatic
    case gpu
    case ffmpeg
    case appleTemporal
    public static var defaultBackend: Self {
        .automatic
    }
}

public enum PreparedAudioMode: String, CaseIterable, Sendable {
    case compatible
    case lossless
}

/// A snapshot of user preferences. A running session keeps its original budget.
public struct PreparationPreferences: Sendable, Equatable {
    public static let audioModeKey = "preparationAudioMode"
    public static let completeFileKey = "preparationCompleteFileBackup"
    public let completeFile: Bool
    public let audioMode: PreparedAudioMode
    public static let maximumGiBKey = "preparationMaximumGiB"
    public static let retainAllKey = "preparationRetainAll"
    public static let windowSecondsKey = "preparationWindowSeconds"
    public static let remuxCacheKey = "preparationExperimentalRemuxCache"
    public static let aiBeforePlaybackKey = "preparationAIBeforePlayback"
    public static let noiseReductionKey = "preparationCleanupNoiseReduction"
    public let noiseReduction: CleanupNoiseReduction
    public let upscalerRanking: [VideoUpscaler]
    public let aiBeforePlayback: Bool
    public let remuxCache: Bool
    public let maximumBytes: Int64
    public let retainAll: Bool
    public let windowSeconds: Double

    public init(maximumBytes: Int64 = 2 * 1024 * 1024 * 1024,
                retainAll: Bool = false, windowSeconds: Double = 60, remuxCache: Bool = true,
                aiBeforePlayback: Bool = false, noiseReduction: CleanupNoiseReduction = CleanupNoiseReduction.defaultBackend,
                upscalerRanking: [VideoUpscaler] = VideoUpscaler.defaultRanking,
                audioMode: PreparedAudioMode = .compatible, completeFile: Bool = false) {
        self.completeFile = completeFile
        self.audioMode = audioMode
        self.maximumBytes = max(1, maximumBytes)
        self.retainAll = retainAll
        self.remuxCache = remuxCache
        self.aiBeforePlayback = aiBeforePlayback
        self.noiseReduction = noiseReduction
        self.upscalerRanking = VideoUpscaler.normalized(upscalerRanking)
        self.windowSeconds = windowSeconds.isFinite ? min(600, max(12, windowSeconds)) : 60
    }

    public static func current(_ defaults: UserDefaults = .standard) -> Self {
        let value = defaults.object(forKey: maximumGiBKey) as? NSNumber
        let gib = min(64, max(1, value?.intValue ?? 2))
        let window = (defaults.object(forKey: windowSecondsKey) as? NSNumber)?.doubleValue ?? 60
        return Self(maximumBytes: Int64(gib) * 1024 * 1024 * 1024,
                    retainAll: defaults.bool(forKey: retainAllKey), windowSeconds: window,
                    remuxCache: true,
                    aiBeforePlayback: defaults.bool(forKey: aiBeforePlaybackKey),
                    noiseReduction: CleanupNoiseReduction(rawValue: defaults.string(forKey: noiseReductionKey) ?? "") ?? CleanupNoiseReduction.defaultBackend,
                    upscalerRanking: VideoUpscaler.ranking(defaults),
                    audioMode: PreparedAudioMode(rawValue: defaults.string(forKey: audioModeKey) ?? "") ?? .compatible,
                    completeFile: defaults.bool(forKey: completeFileKey))
    }
}
