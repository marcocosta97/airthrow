import Foundation

/// Only bounded, normalized cues reach the HLS server, never subtitle paths or headers.
public struct ExternalSubtitles: Sendable {
    public struct Cue: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let text: String
        public let settings: String
    }
    public let name: String
    public let cues: [Cue]
    public static let maximumBytes = 4 * 1024 * 1024

    public init(file: URL) throws {
        guard file.isFileURL, ["srt", "vtt", "ass", "ssa"].contains(file.pathExtension.lowercased()),
              (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw Self.invalid("Choose an SRT, WebVTT, ASS or SSA subtitle file.")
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
        let parsed = try text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Script Info]")
            ? Self.ass(text) : Self.webCues(text)
        guard !parsed.isEmpty else { throw Self.invalid("The subtitle file contains no cues.") }
        cues = parsed.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        let label = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "\"" && $0 != "\\" }.prefix(100))
        self.name = label.isEmpty ? "External subtitles" : label
    }

    private static func webCues(_ text: String) throws -> [Cue] {
        let text = text.replacingOccurrences(of: "\n[\t ]+\n", with: "\n\n", options: .regularExpression)
        var blocks = text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if let header = blocks.first, header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\n") { blocks.removeFirst() }
        var parsed: [Cue] = []
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            if lines[0] == "NOTE" || lines[0].hasPrefix("NOTE ") || lines[0].hasPrefix("NOTE\t") { continue }
            let timingIndex = lines[0].contains("-->") ? 0 : 1
            guard lines.indices.contains(timingIndex), lines.count > timingIndex + 1 else {
                throw invalid("The subtitle file contains an invalid cue. STYLE and REGION blocks are unsupported.")
            }
            let timing = lines[timingIndex].components(separatedBy: "-->")
            let endParts = timing.last!.split(whereSeparator: \.isWhitespace)
            guard timing.count == 2, let endText = endParts.first,
                  let start = timestamp(timing[0].trimmingCharacters(in: .whitespaces)),
                  let end = timestamp(String(endText)) else {
                throw invalid("The subtitle file contains an invalid timestamp.")
            }
            let settings = try cueSettings(endParts.dropFirst().map(String.init))
            try append(start: start, end: end, text: lines[(timingIndex + 1)...].joined(separator: "\n"), settings: settings, to: &parsed)
        }
        return parsed
    }

    /// Native WebVTT represents timing, alignment, static position and basic emphasis.
    /// shortcut: ASS fonts, colors and outlines use receiver styling; animated effects and drawings are rejected until a renderer is requested.
    private static func ass(_ text: String) throws -> [Cue] {
        var section = "", format: [String] = [], styleFormat: [String] = []
        struct Style { let alignment: Int; let left: Double; let right: Double; let vertical: Double }
        var styles: [String: Style] = [:], resolution: (Double?, Double?) = (nil, nil)
        var parsed: [Cue] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") { section = line.lowercased(); continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased(), value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if section == "[script info]" {
                if key == "playresx" { resolution.0 = Double(value) }
                if key == "playresy" { resolution.1 = Double(value) }
            } else if section == "[v4+ styles]" || section == "[v4 styles]" {
                if key == "format" { styleFormat = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
                if key == "style", let name = styleFormat.firstIndex(of: "name"), let align = styleFormat.firstIndex(of: "alignment") {
                    let fields = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                    guard fields.count == styleFormat.count, let alignment = Int(fields[align].trimmingCharacters(in: .whitespaces)) else { throw invalid("Invalid ASS/SSA style.") }
                    let normalized = section == "[v4 styles]" ? [1: 1, 2: 2, 3: 3, 5: 7, 6: 8, 7: 9, 9: 4, 10: 5, 11: 6][alignment] : alignment
                    guard let normalized, (1...9).contains(normalized), styles.count < 1024 else { throw invalid("Invalid ASS/SSA alignment.") }
                    func margin(_ key: String) throws -> Double {
                        guard let index = styleFormat.firstIndex(of: key) else { return 0 }
                        guard let value = Double(fields[index].trimmingCharacters(in: .whitespaces)), value.isFinite, value >= 0, value <= 100_000 else { throw invalid("Invalid ASS/SSA margin.") }
                        return value
                    }
                    styles[fields[name].trimmingCharacters(in: .whitespaces)] = try Style(alignment: normalized, left: margin("marginl"), right: margin("marginr"), vertical: margin("marginv"))
                }
            } else if section == "[events]" {
                if key == "format" { format = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }; continue }
                guard key == "dialogue" else { continue }
                guard format.count <= 32, format.last == "text", Set(format).count == format.count,
                      let startIndex = format.firstIndex(of: "start"), let endIndex = format.firstIndex(of: "end") else { throw invalid("ASS/SSA needs an Events Format ending with Text.") }
                let fields = value.split(separator: ",", maxSplits: format.count - 1, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == format.count,
                      let start = assTimestamp(fields[startIndex]), let end = assTimestamp(fields[endIndex]) else { throw invalid("Invalid ASS/SSA timestamp.") }
                if let effect = format.firstIndex(of: "effect"), !fields[effect].trimmingCharacters(in: .whitespaces).isEmpty { throw invalid("Animated ASS/SSA effects are unsupported. Use a plain text subtitle export.") }
                let style = format.firstIndex(of: "style").flatMap { styles[fields[$0].trimmingCharacters(in: .whitespaces)] }
                var alignment = style?.alignment ?? 2
                func margin(_ key: String, fallback: Double) throws -> Double {
                    guard let index = format.firstIndex(of: key) else { return fallback }
                    guard let value = Double(fields[index].trimmingCharacters(in: .whitespaces)), value.isFinite, value >= 0, value <= 100_000 else { throw invalid("Invalid ASS/SSA margin.") }
                    return value == 0 ? fallback : value
                }
                let margins = try (margin("marginl", fallback: style?.left ?? 0), margin("marginr", fallback: style?.right ?? 0), margin("marginv", fallback: style?.vertical ?? 0))
                var position: (Double, Double)?
                var body = "", remainder = fields.last![...]
                while let open = remainder.firstIndex(of: "{") {
                    body += escaped(String(remainder[..<open]))
                    guard let close = remainder[open...].firstIndex(of: "}") else { throw invalid("Invalid ASS/SSA override.") }
                    let commands = remainder[remainder.index(after: open)..<close].split(separator: "\\", omittingEmptySubsequences: true)
                    for command in commands {
                        let tag = String(command).trimmingCharacters(in: .whitespaces)
                        if tag.hasPrefix("an"), let number = Int(tag.dropFirst(2)), (1...9).contains(number) { alignment = number }
                        else if tag.hasPrefix("a"), let number = Int(tag.dropFirst()),
                                let legacy = [1: 1, 2: 2, 3: 3, 5: 7, 6: 8, 7: 9, 9: 4, 10: 5, 11: 6][number] { alignment = legacy }
                        else if tag.hasPrefix("pos("), tag.hasSuffix(")") {
                            let values = tag.dropFirst(4).dropLast().split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                            guard values.count == 2, let x = resolution.0, let y = resolution.1,
                                  x.isFinite, y.isFinite, x > 0, y > 0,
                                  values.allSatisfy(\.isFinite), (0...x).contains(values[0]), (0...y).contains(values[1]) else { throw invalid("ASS/SSA positioning needs valid PlayResX and PlayResY.") }
                            position = (values[0] / x * 100, values[1] / y * 100)
                        } else if ["b0", "b1", "i0", "i1", "u0", "u1"].contains(tag) {
                            let name = tag.prefix(1)
                            body += tag.hasSuffix("1") ? "<\(name)>" : "</\(name)>"
                        } else if tag.range(of: "^(?:fn.+|fs[0-9.]+|[1-4]?c&H[0-9A-Fa-f]*&?|[1-4]?a(?:lpha)?&H[0-9A-Fa-f]+&?|bord[0-9.]+|shad[0-9.]+|blur[0-9.]+)$", options: .regularExpression) == nil {
                            throw invalid("This ASS/SSA track uses unsupported overrides. Use a plain text subtitle export.")
                        }
                    }
                    remainder = remainder[remainder.index(after: close)...]
                }
                body += escaped(String(remainder))
                body = body.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\h", with: "\u{a0}")
                let horizontal = ["start", "center", "end"][(alignment - 1) % 3]
                let vertical = alignment >= 7 ? "start" : alignment >= 4 ? "center" : "end"
                var point = position ?? (alignment % 3 == 1 ? 5 : alignment % 3 == 2 ? 50 : 95, alignment >= 7 ? 5 : alignment >= 4 ? 50 : 95)
                if position == nil, let x = resolution.0, let y = resolution.1, x.isFinite, y.isFinite, x > 0, y > 0 {
                    guard margins.0 <= x, margins.1 <= x, margins.2 <= y else { throw invalid("ASS/SSA margins exceed the script resolution.") }
                    point = (alignment % 3 == 1 ? margins.0 / x * 100 : alignment % 3 == 0 ? 100 - margins.1 / x * 100 : 50,
                             alignment >= 7 ? margins.2 / y * 100 : alignment >= 4 ? 50 : 100 - margins.2 / y * 100)
                }
                let settings = String(format: "line:%.3f%%,%@ position:%.3f%%,%@ align:%@", locale: Locale(identifier: "en_US_POSIX"), point.1, vertical, point.0, horizontal == "center" ? "center" : horizontal == "start" ? "line-left" : "line-right", horizontal)
                try append(start: start, end: end, text: body, settings: settings, to: &parsed)
            }
        }
        return parsed
    }

    private static func append(start: Double, end: Double, text: String, settings: String, to cues: inout [Cue]) throws {
        guard start >= 0, start < end, end <= 86_400, !text.isEmpty, text.utf8.count <= 16_384,
              !text.contains("-->"), cues.count < 50_000 else { throw invalid("The subtitle file exceeds the cue or timestamp limits.") }
        cues.append(Cue(start: start, end: end, text: text, settings: settings))
    }
    private static func cueSettings(_ values: [String]) throws -> String {
        var keys = Set<String>()
        for value in values {
            let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, keys.insert(String(parts[0])).inserted else { throw invalid("Invalid WebVTT cue settings.") }
            let key = String(parts[0]), setting = String(parts[1])
            let valid: Bool
            switch key {
            case "vertical": valid = ["rl", "lr"].contains(setting)
            case "align": valid = ["start", "center", "end", "left", "right"].contains(setting)
            case "size": valid = percentage(setting)
            case "position", "line":
                let components = setting.split(separator: ",", omittingEmptySubsequences: false)
                let alignments = key == "line" ? ["start", "center", "end"] : ["line-left", "center", "line-right", "auto"]
                let coordinate = components.first.map(String.init) ?? ""
                valid = components.count <= 2 && (components.count == 1 || alignments.contains(String(components[1])))
                    && (percentage(coordinate) || (key == "line" && (coordinate == "auto" || coordinate.range(of: "^-?[0-9]{1,6}$", options: .regularExpression) != nil)))
            default: valid = false
            }
            guard valid else { throw invalid("Unsupported WebVTT cue settings. Use line, position, size, align or vertical.") }
        }
        return values.joined(separator: " ")
    }
    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func percentage(_ value: String) -> Bool {
        guard value.range(of: "^[0-9]{1,3}(?:\\.[0-9]{1,6})?%$", options: .regularExpression) != nil,
              let number = Double(value.dropLast()) else { return false }
        return (0...100).contains(number)
    }
    private static func assTimestamp(_ value: String) -> Double? {
        let value = value.trimmingCharacters(in: .whitespaces)
        guard value.range(of: "^[0-9]{1,2}:[0-9]{2}:[0-9]{2}\\.[0-9]{2}$", options: .regularExpression) != nil else { return nil }
        let parts = value.split(separator: ":")
        return timestamp((parts[0].count == 1 ? "0" : "") + value + "0")
    }
    public var webVTT: Data {
        Data(("WEBVTT\n\n" + cues.map(Self.render).joined()).utf8)
    }
    private static func render(_ cue: Cue) -> String {
        "\(stamp(cue.start)) --> \(stamp(cue.end))\(cue.settings.isEmpty ? "" : " " + cue.settings)\n\(cue.text)\n\n"
    }
    /// Repeat crossing cues so a seek retains captions begun in an earlier segment.
    public func segment(start: Double, end: Double, mediaTimestamp: Double) throws -> Data {
        guard start.isFinite, end.isFinite, mediaTimestamp.isFinite, start >= 0,
              end > start, end <= 86_400, abs(mediaTimestamp) < 86_400 else {
            throw Self.invalid("The subtitle segment has an invalid time range.")
        }
        let ticks = Int64((mediaTimestamp * 90_000).rounded())
        let clock = (ticks % 8_589_934_592 + 8_589_934_592) % 8_589_934_592
        var output = "WEBVTT\nX-TIMESTAMP-MAP=LOCAL:\(Self.stamp(start)),MPEGTS:\(clock)\n\n"
        for cue in cues where cue.start < end && cue.end > start { output += Self.render(cue) }
        return Data(output.utf8)
    }
    private static func timestamp(_ value: String) -> Double? {
        guard value.range(of: "^(?:[0-9]{2}:)?[0-9]{2}:[0-9]{2}[.,][0-9]{3}$", options: .regularExpression) != nil else { return nil }
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        guard let seconds = Double(parts.last!), seconds >= 0, seconds < 60,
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
