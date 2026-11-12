import Foundation

/// A user-selected, bounded text track. Only parsed cues reach the HLS server;
/// file paths, WebVTT headers and arbitrary playlist directives never do.
public struct ExternalSubtitles: Sendable {
    public struct Cue: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let text: String
    }
    public let name: String
    public let cues: [Cue]
    public static let maximumBytes = 4 * 1024 * 1024

    public init(file: URL) throws {
        guard file.isFileURL, ["srt", "vtt"].contains(file.pathExtension.lowercased()),
              (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw Self.invalid("Choose an SRT or WebVTT subtitle file.")
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let data = try input.read(upToCount: Self.maximumBytes + 1) ?? Data()
        try self.init(data: data, name: file.deletingPathExtension().lastPathComponent)
    }

    public init(data: Data, name: String = "External subtitles") throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              var text = String(data: data, encoding: .utf8) else {
            throw Self.invalid("Subtitles must be UTF-8 text, up to 4 MiB.")
        }
        if text.first == "\u{feff}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t" }) else {
            throw Self.invalid("The subtitle file contains invalid text.")
        }
        text = text.replacingOccurrences(of: "\n[\t ]+\n", with: "\n\n", options: .regularExpression)
        var blocks = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if let header = blocks.first, header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\n") { blocks.removeFirst() }
        var parsed: [Cue] = []
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            if lines[0] == "NOTE" || lines[0].hasPrefix("NOTE ") || lines[0].hasPrefix("NOTE\t") { continue }
            let timingIndex = lines[0].contains("-->") ? 0 : 1
            guard lines.indices.contains(timingIndex), lines.count > timingIndex + 1 else {
                throw Self.invalid("The subtitle file contains an invalid cue.")
            }
            let timing = lines[timingIndex].components(separatedBy: "-->")
            guard timing.count == 2,
                  let start = Self.timestamp(timing[0].trimmingCharacters(in: .whitespaces)),
                  let end = Self.timestamp(String(timing[1].trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace })),
                  start < end, end <= 86_400 else {
                throw Self.invalid("The subtitle file contains an invalid timestamp.")
            }
            // shortcut: WebVTT cue positioning is omitted; preserve settings when authored layout is needed.
            let body = lines[(timingIndex + 1)...].joined(separator: "\n")
            guard body.utf8.count <= 16_384, !body.contains("-->"), parsed.count < 50_000 else {
                throw Self.invalid("The subtitle file exceeds the cue limits.")
            }
            parsed.append(Cue(start: start, end: end, text: body))
        }
        guard !parsed.isEmpty else { throw Self.invalid("The subtitle file contains no cues.") }
        cues = parsed.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        let label = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "\"" && $0 != "\\" }.prefix(100))
        self.name = label.isEmpty ? "External subtitles" : label
    }

    public var webVTT: Data {
        Data(("WEBVTT\n\n" + cues.map { "\(Self.stamp($0.start)) --> \(Self.stamp($0.end))\n\($0.text)\n\n" }.joined()).utf8)
    }

    /// Repeat crossing cues in each segment, keeping their original timestamps
    /// so a distant seek retains captions that began in an earlier segment.
    public func segment(start: Double, end: Double, mediaTimestamp: Double) throws -> Data {
        guard start.isFinite, end.isFinite, mediaTimestamp.isFinite, start >= 0,
              end > start, end <= 86_400, abs(mediaTimestamp) < 86_400 else {
            throw Self.invalid("The subtitle segment has an invalid time range.")
        }
        let ticks = Int64((mediaTimestamp * 90_000).rounded())
        let clock = (ticks % 8_589_934_592 + 8_589_934_592) % 8_589_934_592
        var output = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:\(Self.stamp(start)),MPEGTS:\(clock)\n\n"
        for cue in cues where cue.start < end && cue.end > start {
            output += "\(Self.stamp(cue.start)) --> \(Self.stamp(cue.end))\n\(cue.text)\n\n"
        }
        return Data(output.utf8)
    }

    private static func timestamp(_ value: String) -> Double? {
        guard value.range(of: "^(?:[0-9]{2}:)?[0-9]{2}:[0-9]{2}[.,][0-9]{3}$", options: .regularExpression) != nil else { return nil }
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.dropLast().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let seconds = Double(parts.last!), seconds.isFinite, seconds >= 0, seconds < 60,
              let minutes = Double(parts[parts.count - 2]), minutes >= 0, minutes < 60 else { return nil }
        let hours = parts.count == 3 ? Double(parts[0]) : 0
        guard let hours, hours >= 0, hours < 24 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
    private static func stamp(_ seconds: Double) -> String {
        let ms = Int64((seconds * 1000).rounded())
        return String(format: "%02lld:%02lld:%02lld.%03lld", locale: Locale(identifier: "en_US_POSIX"),
                      ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
    private static func invalid(_ message: String) -> AppFailure { AppFailure(.invalidRequest, message) }
}
