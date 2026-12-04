import Foundation

/// Maps the diarizer's clusters of a past meeting's saved recording to the labels its live
/// transcript already has (voiceprints patch, backfill). Pure.
public enum MeetingSpeakerAligner {
    public struct Segment: Equatable, Sendable {
        public let cluster: String
        public let start: Double
        public let end: Double

        public init(cluster: String, start: Double, end: Double) {
            self.cluster = cluster
            self.start = start
            self.end = end
        }
    }

    public struct Match: Equatable, Sendable {
        public let cluster: String
        public let overlapSeconds: Double

        public init(cluster: String, overlapSeconds: Double) {
            self.cluster = cluster
            self.overlapSeconds = overlapSeconds
        }
    }

    /// A line is taken to run until the next line starts, but no longer than this: a long
    /// pause before the next line is not the speaker's.
    public static let maximumLineSeconds: Double = 60
    /// The label's lines must be at least this share one cluster's speech, and that cluster's
    /// speech under labelled lines at least this share the label's, so neither a label split
    /// between voices nor a cluster that merged two speakers yields a voice.
    public static let minimumPurity: Double = 2.0 / 3.0

    /// Label → cluster for every label that names one voice ("You", "Speaker N", "Local
    /// speaker N"). Each `[HH:mm:ss]` line runs from its time to the next line's (at most
    /// `maximumLineSeconds`); the time is the wall clock of `timelineStart` plus the offset
    /// into the recording, as the live formatter wrote it (in `timeZone`). Unattributed lines
    /// ("Others", "Multiple speakers") only end the line before them.
    public static func align(
        transcript: String, timelineStart: Date, segments: [Segment], timeZone: TimeZone = .current
    ) -> [String: Match] {
        let lines = timedLines(transcript: transcript, timelineStart: timelineStart, timeZone: timeZone)
        var overlap: [String: [String: Double]] = [:]
        for line in lines where isVoiceLabel(line.label) {
            let end = line.end
            guard end > line.offset else { continue }
            for segment in segments {
                let shared = min(end, segment.end) - max(line.offset, segment.start)
                if shared > 0 { overlap[line.label, default: [:]][segment.cluster, default: 0] += shared }
            }
        }

        var clusterTotals: [String: Double] = [:]
        for byCluster in overlap.values {
            for (cluster, seconds) in byCluster { clusterTotals[cluster, default: 0] += seconds }
        }
        var matches: [String: Match] = [:]
        for (label, byCluster) in overlap {
            let total = byCluster.values.reduce(0, +)
            guard total > 0,
                  let best = byCluster.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }),
                  best.value / total >= minimumPurity,
                  let clusterTotal = clusterTotals[best.key], best.value / clusterTotal >= minimumPurity
            else { continue }
            matches[label] = Match(cluster: best.key, overlapSeconds: best.value)
        }
        return matches
    }

    /// A speaker line placed in the recording: its offset from the start, and where it is
    /// taken to end (the next line, at most `maximumLineSeconds` on).
    public struct TimedLine: Equatable, Sendable {
        public let label: String
        public let timestamp: String
        public let offset: Double
        public let end: Double
        /// Which line of the transcript it is.
        public let ref: MeetingSpeakerRewrite.LineRef
    }

    /// The transcript's speaker lines placed in the recording (see `align`).
    public static func timedLines(transcript: String, timelineStart: Date, timeZone: TimeZone = .current) -> [TimedLine] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let clock = calendar.dateComponents([.hour, .minute, .second], from: timelineStart)
        let startOfDay = Double((clock.hour ?? 0) * 3600 + (clock.minute ?? 0) * 60 + (clock.second ?? 0))

        var placed: [(line: MeetingSpeakerRewrite.SpeakerLine, offset: Double)] = []
        var dayCarry: Double = 0
        for line in MeetingSpeakerRewrite.speakerLines(in: transcript) {
            guard let seconds = secondsOfDay(line.timestamp) else { continue }
            var offset = (seconds - startOfDay).truncatingRemainder(dividingBy: 86_400)
            if offset < 0 { offset += 86_400 }
            offset += dayCarry
            // A meeting past 24 h wraps again; anything else running backwards is noise.
            if let previous = placed.last?.offset, offset + 43_200 < previous {
                dayCarry += 86_400
                offset += 86_400
            }
            placed.append((line, offset))
        }
        return placed.enumerated().map { index, line in
            let next = index + 1 < placed.count ? placed[index + 1].offset : .infinity
            let end = min(max(next, line.offset), line.offset + maximumLineSeconds)
            return TimedLine(label: line.line.label, timestamp: line.line.timestamp, offset: line.offset, end: end, ref: line.line.ref)
        }
    }

    /// The longest a voice sample plays.
    public static let maximumSampleSeconds: Double = 8
    /// A stretch shorter than this is too short to tell a voice by; such a label gets no sample.
    public static let minimumSampleSeconds: Double = 2

    /// Where to hear `label`'s voice: the longest stretch of `cluster`'s own diarized speech
    /// that lies within the label's lines (each line runs as in `align`), so the sample plays
    /// the label's speaker and never a neighbour talking after a short remark. Clipped to
    /// `maximumSampleSeconds`; nil when no stretch reaches `minimumSampleSeconds`.
    public static func voiceSample(
        label: String, cluster: String, transcript: String, timelineStart: Date, segments: [Segment],
        timeZone: TimeZone = .current
    ) -> SpeakerVoiceSample? {
        let spans = timedLines(transcript: transcript, timelineStart: timelineStart, timeZone: timeZone)
            .filter { $0.label == label && $0.end > $0.offset }
        var best: (start: Double, seconds: Double)?
        for segment in segments where segment.cluster == cluster {
            for span in spans {
                let start = max(segment.start, span.offset)
                let seconds = min(segment.end, span.end) - start
                if seconds > (best?.seconds ?? 0) { best = (start, seconds) }
            }
        }
        guard let best, best.seconds >= minimumSampleSeconds else { return nil }
        return SpeakerVoiceSample(start: best.start, seconds: min(best.seconds, maximumSampleSeconds))
    }

    /// A label that stands for one voice: "You", "Speaker N" or "Local speaker N".
    public static func isVoiceLabel(_ label: String) -> Bool {
        MeetingSpeakerLabels.isDiarizedLabel(label) || label.localizedCaseInsensitiveCompare("You") == .orderedSame
    }

    private static func secondsOfDay(_ timestamp: String) -> Double? {
        let parts = timestamp.split(separator: ":").map { Int($0) }
        guard parts.count == 3 || parts.count == 2, parts.allSatisfy({ $0 != nil }) else { return nil }
        let values = parts.compactMap { $0 }
        return values.count == 3
            ? Double(values[0] * 3600 + values[1] * 60 + values[2])
            : Double(values[0] * 60 + values[1])
    }
}

/// What the backfill proposes for review. Pure.
public enum SpeakerBackfillPolicy {
    /// A meeting whose recording failed to diarize this many times is not taken again; its
    /// labels stay recorded without voices, as for a meeting whose recording is gone.
    public static let maximumScanFailures = 3

    public struct VoiceProposal: Equatable, Sendable {
        public let personID: String
        public let score: Float
        public let isChecked: Bool

        public init(personID: String, score: Float, isChecked: Bool) {
            self.personID = personID
            self.score = score
            self.isChecked = isChecked
        }
    }

    /// Bars for a voice heard in a saved recording rather than live. The saved recording is a
    /// mono average of the microphone and the call, so a remote voice reaches the diarizer at
    /// half level under room noise, and its centroid scores lower against voices enrolled from
    /// the clean call channel. A checked proposal becomes a name with one "Accept all checked",
    /// so it keeps the live bars for an automatic name (a wrong name costs as much here). An
    /// unchecked one costs only a glance, so the floor drops from the live 0.50 to 0.40, to keep
    /// the true matches the weaker channel pushes down in view. Untuned, like the live bars.
    public static let savedRecordingThresholds = SpeakerVoiceprintMatcher.Thresholds(
        auto: SpeakerVoiceprintMatcher.autoThreshold,
        openFieldAuto: SpeakerVoiceprintMatcher.openFieldAutoThreshold,
        margin: SpeakerVoiceprintMatcher.minimumMargin,
        suggestion: 0.40
    )

    /// Phase 1's proposal for one meeting: who the other invitee is, and which remote labels
    /// get them.
    public struct OneOnOne: Equatable, Sendable {
        public let personID: String
        /// The remote label holding at least `dominantShare` of the remote lines: proposed checked.
        public let dominantLabel: String
        /// The meeting's other remote labels: proposed unchecked, as possibly the same person
        /// (diarization split the voice) or a brief other speaker; a scan can't tell which.
        public let otherLabels: Set<String>

        public init(personID: String, dominantLabel: String, otherLabels: Set<String>) {
            self.personID = personID
            self.dominantLabel = dominantLabel
            self.otherLabels = otherLabels
        }
    }

    /// A one-on-one's remote label is taken for the invitee when it holds at least this share of
    /// the remote lines. Diarization often splits a small second label off the one remote voice;
    /// a meeting where more people joined than invited spreads its lines wider. Alex's split
    /// one-on-ones run 78–95% (QM-443).
    public static let dominantShare: Double = 0.75

    /// Phase 1, the one-on-one bootstrap: the meeting's one calendar person besides you, for its
    /// remote speaker ("Speaker N"; unattributed "Others" lines and in-room "Local speaker N"
    /// labels aside) holding at least `dominantShare` of the remote lines, so also when it is
    /// the only one. No voice match is needed; Alex confirms. `attendees` are the meeting's
    /// calendar people, merges resolved; `lineCounts` the number of lines of each label.
    public static func oneOnOne(attendees: [String], selfPersonID: String, lineCounts: [String: Int]) -> OneOnOne? {
        let others = Set(attendees).subtracting([selfPersonID])
        let remote = lineCounts.filter { MeetingSpeakerLabels.systemSpeakerNumber($0.key) != nil && $0.value > 0 }
        let total = remote.values.reduce(0, +)
        guard others.count == 1, let person = others.first,
              let dominant = remote.max(by: { $0.value < $1.value }),
              Double(dominant.value) / Double(total) >= dominantShare
        else { return nil }
        return OneOnOne(personID: person, dominantLabel: dominant.key, otherLabels: Set(remote.keys).subtracting([dominant.key]))
    }

    /// Phase 2: a speaker of a saved recording against the enrolled voices, at
    /// `savedRecordingThresholds`. A match strong enough to name a live speaker is checked.
    public static func voiceProposal(
        centroid: [Float], people: [SpeakerVoiceprintMatcher.Person], field: SpeakerVoiceprintMatcher.Field
    ) -> VoiceProposal? {
        switch SpeakerVoiceprintMatcher.decide(
            centroid: centroid, people: people, field: field, thresholds: savedRecordingThresholds
        ) {
        case .auto(let personID, let score): return VoiceProposal(personID: personID, score: score, isChecked: true)
        case .suggestion(let personID, let score): return VoiceProposal(personID: personID, score: score, isChecked: false)
        case nil: return nil
        }
    }
}
