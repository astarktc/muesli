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
        guard label.range(of: #"^Speaker \d+$"#, options: .regularExpression) != nil else { return nil }
        return Int(label.dropFirst("Speaker ".count))
    }

    /// A person's name as a speaker label: one to four words, each starting with a letter that
    /// is not lowercase (lowercase particles allowed between words), made of letters, marks,
    /// apostrophes, hyphens and periods, at most 32 characters, and not a built-in label.
    /// Digits, colons and lowercase starts are what keep ordinary text out of it.
    public static func isNameLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= maximumLength, !isBuiltInLabel(label) else { return false }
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

    /// The transcript view's rule: built-in labels anywhere, and name labels on timestamped
    /// speaker lines only, where Muesli itself writes every speaker. An untimestamped line such
    /// as "Product: launch moved" stays plain text.
    public static func isSpeakerLabel(_ label: String, timestamped: Bool) -> Bool {
        isBuiltInLabel(label) || (timestamped && isNameLabel(label))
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
    public struct SpeakerLine: Equatable, Sendable {
        public let timestamp: String
        public let label: String
    }

    /// Every timestamped line whose label passes the transcript view's speaker rule.
    public static func speakerLines(in transcript: String) -> [SpeakerLine] {
        transcript.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
            guard let prefix = prefix(of: line),
                  MeetingSpeakerLabels.isSpeakerLabel(String(line[prefix.label]), timestamped: true) else { return nil }
            return SpeakerLine(timestamp: String(line[prefix.timestamp]), label: String(line[prefix.label]))
        }
    }

    /// Timestamps of the lines labelled exactly `label`, in transcript order.
    public static func timestamps(of label: String, in transcript: String) -> [String] {
        transcript.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
            guard let prefix = prefix(of: line), line[prefix.label] == label else { return nil }
            return String(line[prefix.timestamp])
        }
    }

    /// Relabels the lines labelled exactly `label` as `newLabel`; with `timestamps`, only the
    /// lines at those times. Returns the transcript and the timestamps of the lines changed.
    public static func rewrite(
        _ transcript: String,
        label: String,
        to newLabel: String,
        onlyAt timestamps: Set<String>? = nil
    ) -> (transcript: String, rewritten: [String]) {
        var rewritten: [String] = []
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let prefix = prefix(of: line), line[prefix.label] == label else { return String(line) }
            let timestamp = String(line[prefix.timestamp])
            if let timestamps, !timestamps.contains(timestamp) { return String(line) }
            rewritten.append(timestamp)
            return String(line[..<prefix.label.lowerBound]) + newLabel + String(line[prefix.label.upperBound...])
        }
        return (lines.joined(separator: "\n"), rewritten)
    }

    /// `[<timestamp>] <label>:` at the start of a line (after optional indentation).
    private static func prefix(of line: Substring) -> (timestamp: Range<Substring.Index>, label: Range<Substring.Index>)? {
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
