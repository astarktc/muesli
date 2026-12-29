import Foundation

/// Speaker labels in a meeting transcript, whose speaker lines read `[HH:mm:ss] <label>: <text>`.
///
/// A named speaker's name is written into the transcript text in place of its "Speaker N"
/// label, so everything that reads the transcript (Send to another Mac, summaries, Ask
/// Meetings, exports) sees the name with no format change. A Mac that receives a renamed
/// transcript needs only `isSpeakerLabel` to render the name as a speaker.
public enum MeetingSpeakerLabels {
    /// The transcript view's own limit for a speaker label.
    public static let maximumLength = 32
    public static let maximumNameWords = 4

    /// Lowercase name particles accepted between other words ("Ludwig van Beethoven").
    private static let nameParticles: Set<String> = [
        "al", "bin", "da", "das", "de", "del", "della", "den", "der", "di", "do", "dos", "du",
        "el", "la", "le", "st.", "ten", "ter", "van", "von", "y", "zu",
    ]

    /// Labels Muesli writes itself, matched case-insensitively as the transcript view does.
    public static func isBuiltInLabel(_ label: String) -> Bool {
        for fixed in ["You", "Others", "Multiple speakers", "Unknown speaker"]
        where label.localizedCaseInsensitiveCompare(fixed) == .orderedSame {
            return true
        }
        return isDiarizedLabel(label) || label.localizedCaseInsensitiveCompare("Local speaker") == .orderedSame
    }

    /// "Speaker N" (system audio) and "Local speaker N" (in-room microphone): one diarized
    /// voice each, so they are the labels a person can be given.
    public static func isDiarizedLabel(_ label: String) -> Bool {
        label.range(of: #"^(Speaker|Local speaker)\s+\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// N of "Speaker N", the system-audio numbering.
    public static func systemSpeakerNumber(_ label: String) -> Int? {
        DiarizedSeries.system.number(label)
    }

    /// One channel's diarized labels: "Speaker N" for the call's audio, "Local speaker N" for
    /// the in-room microphone.
    public struct DiarizedSeries: Equatable, Sendable {
        public let prefix: String

        public static let system = DiarizedSeries(prefix: "Speaker ")
        public static let mic = DiarizedSeries(prefix: "Local speaker ")

        /// The series a live channel ("system", "mic") labels its speakers with.
        public init?(channel: String) {
            switch channel {
            case "system": self = .system
            case "mic": self = .mic
            default: return nil
            }
        }

        private init(prefix: String) { self.prefix = prefix }

        /// N of a label of this series, written as the diarizer writes it.
        public func number(_ label: String) -> Int? {
            guard label.hasPrefix(prefix), let number = Int(label.dropFirst(prefix.count)), number >= 0,
                  label == self.label(number) else { return nil }
            return number
        }

        public func label(_ number: Int) -> String { prefix + String(number) }
    }

    /// A person's name as a speaker label: one to four words, each starting with a letter that
    /// is not lowercase (lowercase particles allowed between words), made of letters, marks,
    /// apostrophes, hyphens and periods, at most 32 characters, and not a built-in label.
    /// Digits, colons and lowercase starts are what keep ordinary text out of it. It must also
    /// pass the transcript parser's own rule, so every name written renders as a speaker.
    public static func isNameLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= maximumLength, !isBuiltInLabel(label),
              SpeakerTranscriptRewriter.isLikelySpeakerLabel(label) else { return false }
        let words = label.split(separator: " ", omittingEmptySubsequences: false)
        guard (1...maximumNameWords).contains(words.count) else { return false }
        for (index, word) in words.enumerated() {
            guard let first = word.first, first.isLetter,
                  word.unicodeScalars.allSatisfy(isNameScalar) else { return false }
            if first.isLowercase {
                let isInnerParticle = index > 0 && index < words.count - 1
                guard isInnerParticle, nameParticles.contains(String(word)) else { return false }
            }
        }
        return true
    }

    /// The transcript parser's rule for a timestamped line, where Muesli itself writes every
    /// speaker: a label of ours, or any name upstream's rename or summary may have written.
    public static func isSpeakerLabel(_ label: String) -> Bool {
        SpeakerTranscriptRewriter.isLikelySpeakerLabel(label)
    }

    /// A person's display name made into a name label, or nil when nothing usable remains.
    /// "Doe, Jane" becomes "Jane Doe"; a bracketed suffix ("(Contractor)") and an email
    /// address's domain are dropped; an all-lowercase name is capitalized; words past the
    /// length limits are dropped from the end.
    public static func nameLabel(forDisplayName displayName: String) -> String? {
        var name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        if let at = name.firstIndex(of: "@") {
            name = String(name[..<at]).replacingOccurrences(of: #"[._]+"#, with: " ", options: .regularExpression)
        }
        let commaParts = name.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if commaParts.count == 2, !commaParts[0].isEmpty, !commaParts[1].isEmpty {
            name = "\(commaParts[1]) \(commaParts[0])"
        }
        let cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { isNameScalar($0) ? $0 : " " }))
        var words = cleaned.split(separator: " ").map(String.init)
        if !words.isEmpty, words.allSatisfy({ $0 == $0.lowercased() }) {
            words = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        }
        while !words.isEmpty {
            let candidate = words.joined(separator: " ")
            if words.count <= maximumNameWords, candidate.count <= maximumLength {
                return isNameLabel(candidate) ? candidate : nil
            }
            words.removeLast()
        }
        return nil
    }

    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.letters.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar)
            || "'’-.".unicodeScalars.contains(scalar)
    }
}

/// Reads and rewrites the label of timestamped speaker lines, touching nothing but the label
/// between `] ` and the first `:`. "Speaker 1" never matches "Speaker 12", and a label quoted
/// inside a line's text is never changed.
public enum MeetingSpeakerRewrite {
    /// Which line of a transcript a speaker line is, independent of its label: its timestamp, a
    /// digest of everything after the label (the colon and the text), which occurrence of that
    /// pair it is in transcript order, and how many lines share the pair. Renaming rewrites only
    /// labels, so it changes none of the four: two speakers that come to share a name keep their
    /// own lines even when both speak in the same second, and a transcript that gains lines
    /// before them (a resumed meeting) still finds them. A line whose text another writer
    /// changed no longer resolves, and neither does any line of a pair that gained or lost a
    /// line: once one of two identical lines is gone, which one is left cannot be told, so
    /// neither keeps its identity (it fails closed rather than passing to the other line).
    /// Kept in our own table, never in the transcript.
    public struct LineRef: Codable, Hashable, Sendable {
        public let timestamp: String
        public let digest: String
        public let occurrence: Int
        /// Lines in the transcript with this timestamp and digest; 1 for a unique line.
        public let count: Int

        public init(timestamp: String, digest: String, occurrence: Int, count: Int = 1) {
            self.timestamp = timestamp
            self.digest = digest
            self.occurrence = occurrence
            self.count = count
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            timestamp = try container.decode(String.self, forKey: .timestamp)
            digest = try container.decode(String.self, forKey: .digest)
            occurrence = try container.decode(Int.self, forKey: .occurrence)
            count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 1
        }

        private enum CodingKeys: String, CodingKey {
            case timestamp = "t", digest = "d", occurrence = "n", count = "c"
        }
    }

    public struct SpeakerLine: Equatable, Sendable {
        public let timestamp: String
        public let label: String
        public let ref: LineRef
    }

    /// Every timestamped line whose label passes the transcript view's speaker rule.
    public static func speakerLines(in transcript: String) -> [SpeakerLine] {
        prefixedLines(in: transcript).compactMap { line in
            guard MeetingSpeakerLabels.isSpeakerLabel(line.label) else { return nil }
            return SpeakerLine(timestamp: line.ref.timestamp, label: line.label, ref: line.ref)
        }
    }

    /// Timestamps of the lines labelled exactly `label`, in transcript order.
    public static func timestamps(of label: String, in transcript: String) -> [String] {
        lines(of: label, in: transcript).map(\.timestamp)
    }

    /// The lines labelled exactly `label`, in transcript order.
    public static func lines(of label: String, in transcript: String) -> [LineRef] {
        prefixedLines(in: transcript).filter { $0.label == label }.map(\.ref)
    }

    /// The label each line carries now; a line that no longer exists is absent.
    public static func labels(in transcript: String) -> [LineRef: String] {
        Dictionary(prefixedLines(in: transcript).map { ($0.ref, $0.label) }, uniquingKeysWith: { first, _ in first })
    }

    /// The line behind each of the transcript view's messages, keyed by message index (its
    /// `TranscriptChatMessage.id`: messages count the non-blank lines), for the messages whose
    /// line has a `[<timestamp>] <label>:` prefix.
    public static func linesByMessage(in transcript: String) -> [Int: LineRef] {
        var lines: [Int: LineRef] = [:]
        var message = 0
        for (line, prefixed) in identified(transcript) {
            let ref = prefixed?.ref
            if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            lines[message] = ref
            message += 1
        }
        return lines
    }

    /// Relabels every line labelled exactly `label` as `newLabel`.
    public static func rewrite(_ transcript: String, label: String, to newLabel: String) -> String {
        rewrite(transcript, lines: nil, label: label, to: newLabel).transcript
    }

    /// Relabels the lines in `lines` that carry `label` as `newLabel`, and returns the lines it
    /// changed. A line of `lines` that no longer carries `label` is left alone and missing from
    /// `rewritten`, so a caller can tell the transcript changed under it.
    public static func rewrite(
        _ transcript: String,
        lines: Set<LineRef>?,
        label: String,
        to newLabel: String
    ) -> (transcript: String, rewritten: [LineRef]) {
        var rewritten: [LineRef] = []
        let rewrittenLines = identified(transcript).map { line, prefixed -> String in
            guard let (prefix, ref) = prefixed else { return String(line) }
            guard line[prefix.label] == label, lines?.contains(ref) ?? true else { return String(line) }
            rewritten.append(ref)
            return String(line[..<prefix.label.lowerBound]) + newLabel + String(line[prefix.label.upperBound...])
        }
        return (rewrittenLines.joined(separator: "\n"), rewritten)
    }

    /// Every line with a `[<timestamp>] <label>:` prefix, whatever its label.
    static func prefixedLines(in transcript: String) -> [(ref: LineRef, label: String)] {
        identified(transcript).compactMap { line, prefixed in
            prefixed.map { ($0.ref, String(line[$0.prefix.label])) }
        }
    }

    private typealias Prefix = (timestamp: Range<Substring.Index>, label: Range<Substring.Index>)

    /// Every line of the transcript, with its prefix and `LineRef` when it has a
    /// `[<timestamp>] <label>:` prefix: lines with one timestamp and text are numbered in
    /// transcript order and counted.
    private static func identified(_ transcript: String) -> [(line: Substring, prefixed: (prefix: Prefix, ref: LineRef)?)] {
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: false)
        let keyed = lines.map { line -> (prefix: Prefix, timestamp: String, digest: String)? in
            guard let prefix = prefix(of: line) else { return nil }
            return (prefix, String(line[prefix.timestamp]), digest(line[prefix.label.upperBound...]))
        }
        var counts: [String: Int] = [:]
        for case let key? in keyed { counts[key.timestamp + "|" + key.digest, default: 0] += 1 }
        var seen: [String: Int] = [:]
        return zip(lines, keyed).map { line, key in
            guard let key else { return (line, nil) }
            let pair = key.timestamp + "|" + key.digest
            let occurrence = seen[pair, default: 0]
            seen[pair] = occurrence + 1
            let ref = LineRef(timestamp: key.timestamp, digest: key.digest, occurrence: occurrence, count: counts[pair] ?? 1)
            return (line, (key.prefix, ref))
        }
    }

    /// 64-bit FNV-1a of the UTF-8 bytes, in hex: stable across launches and Macs, unlike `Hasher`.
    private static func digest(_ text: Substring) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// `[<timestamp>] <label>:` at the start of a line (after optional indentation).
    private static func prefix(of line: Substring) -> Prefix? {
        guard let open = line.firstIndex(where: { $0 != " " && $0 != "\t" }), line[open] == "[",
              let close = line[open...].firstIndex(of: "]") else { return nil }
        var labelStart = line.index(after: close)
        while labelStart < line.endIndex, line[labelStart] == " " { labelStart = line.index(after: labelStart) }
        guard labelStart > line.index(after: close) || labelStart == line.endIndex,
              let colon = line[labelStart...].firstIndex(of: ":"), colon > labelStart else { return nil }
        let timestampStart = line.index(after: open)
        guard close > timestampStart else { return nil }
        return (timestampStart..<close, labelStart..<colon)
    }
}
