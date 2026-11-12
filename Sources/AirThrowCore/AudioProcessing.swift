import Foundation

/// Per-video adjustments; positive delay makes audio play later.
public struct AudioProcessingOptions: Sendable, Equatable {
    public let delaySeconds: Double
    public let nightMode: Bool
    public let binaural: Bool
    public var isActive: Bool { delaySeconds != 0 || nightMode || binaural }

    public init(delaySeconds: Double = 0, nightMode: Bool = false, binaural: Bool = false) {
        self.delaySeconds = delaySeconds.isFinite ? min(3, max(-3, delaySeconds)) : 0
        self.nightMode = nightMode
        self.binaural = binaural
    }

    func filter(relativeStart: Double, duration: Double) -> String {
        let offset = (relativeStart.isFinite ? relativeStart : 0) + delaySeconds
        var filters = ["asetpts=PTS-STARTPTS"]
        if offset > 0 { filters.append("adelay=delays=\(MediaClock.seconds(offset * 1000)):all=1") }
        if offset < 0 { filters += ["atrim=start=\(MediaClock.seconds(-offset))", "asetpts=PTS-STARTPTS"] }
        if nightMode {
            filters += ["acompressor=threshold=0.125:ratio=4:attack=20:release=250:makeup=2",
                        "alimiter=limit=0.8:level=0:latency=1"]
        }
        filters += ["apad", "atrim=duration=\(MediaClock.seconds(duration))"]
        return filters.joined(separator: ",")
    }
}
