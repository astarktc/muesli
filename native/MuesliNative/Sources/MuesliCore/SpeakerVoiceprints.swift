import Foundation

/// A diarized speaker of one meeting as the stop path hands it to the store: its diarization
/// label, its voice (nil under `VoiceprintExemplars.minimumSpeechSeconds`) and its speech.
public struct MeetingSpeakerObservation: Equatable, Sendable {
    public let key: String
    public let centroid: [Float]?
    public let speechSeconds: Double
    /// Where in the meeting's saved recording this voice can be heard alone, when known
    /// (`MeetingSpeakerAligner.voiceSample`). Stored only with a voice.
    public let sample: SpeakerVoiceSample?

    public init(key: String, centroid: [Float]?, speechSeconds: Double, sample: SpeakerVoiceSample? = nil) {
        self.key = key
        self.centroid = centroid
        self.speechSeconds = speechSeconds
        self.sample = sample
    }
}

/// A stretch of a meeting's saved recording where one speaker's voice is heard: seconds from
/// the recording's start, and its length.
public struct SpeakerVoiceSample: Equatable, Sendable {
    public let start: Double
    public let seconds: Double

    public init(start: Double, seconds: Double) {
        self.start = start
        self.seconds = seconds
    }
}

/// Speaker embedding vectors: the 256-d WeSpeaker embeddings FluidAudio's diarizer computes.
/// Only "same dimension, finite, non-zero" is assumed. The vector helpers are ported from
/// upstream PR #782 (Muesli-HQ/muesli, MIT).
public enum SpeakerVoiceVector {
    /// Non-empty, all finite, non-zero norm.
    public static func isUsable(_ vector: [Float]) -> Bool {
        guard !vector.isEmpty, vector.allSatisfy(\.isFinite) else { return false }
        return vector.contains { $0 != 0 }
    }

    /// The unit vector, or nil when `vector` is unusable.
    public static func normalized(_ vector: [Float]) -> [Float]? {
        guard isUsable(vector) else { return nil }
        let normSquared = vector.reduce(Float(0)) { $0 + $1 * $1 }
        guard normSquared.isFinite, normSquared > 0 else { return nil }
        let norm = normSquared.squareRoot()
        let unit = vector.map { $0 / norm }
        return isUsable(unit) ? unit : nil
    }

    /// Cosine similarity, or nil when either vector is unusable or the dimensions differ.
    public static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float? {
        guard lhs.count == rhs.count, isUsable(lhs), isUsable(rhs) else { return nil }
        var dot: Float = 0
        var lhsSquares: Float = 0
        var rhsSquares: Float = 0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
            lhsSquares += lhs[index] * lhs[index]
            rhsSquares += rhs[index] * rhs[index]
        }
        let similarity = dot / (lhsSquares.squareRoot() * rhsSquares.squareRoot())
        return similarity.isFinite ? similarity : nil
    }

    /// float32 little-endian, as stored in the `embedding` columns.
    public static func encode(_ vector: [Float]) -> Data {
        var data = Data(capacity: vector.count * 4)
        for value in vector {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func decode(_ data: Data) -> [Float]? {
        guard !data.isEmpty, data.count % 4 == 0 else { return nil }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: 4).map { offset in
            let bits = UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
            return Float(bitPattern: bits)
        }
    }
}

/// Which voices a person keeps (their exemplars in `muesli_voiceprints`).
///
/// One averaged centroid per person would blur the conditions a voice is heard in: a Teams
/// call, a Zoom call, a browser call and the room each shift the embedding. A person therefore
/// keeps up to `maximumPerPerson` exemplars, each from at least `minimumSpeechSeconds` of one
/// meeting's speech, and a speaker is scored against a person by its best exemplar
/// (`SpeakerVoiceprintMatcher`).
///
/// More samples of a condition already represented add almost nothing to that best score, so
/// past the cap the store drops the most redundant exemplar: the one most similar to another
/// exemplar of the same person (ties: the older one). That keeps one representative of each
/// condition instead of many of the most common one. An exemplar Alex named by hand
/// (`isManual`) is never dropped in favour of one from a confirmed automatic match: while the
/// newcomer is automatic, only automatic exemplars (itself included) can go; a manual
/// newcomer drops an automatic exemplar while any remains, else the most redundant manual one.
/// Only confirmed voices ever become exemplars; the store enforces that.
public enum VoiceprintExemplars {
    public static let maximumPerPerson = 20
    public static let minimumSpeechSeconds: Double = 10

    public struct Exemplar: Equatable, Sendable {
        /// nil for the newcomer.
        public let id: Int64?
        public let embedding: [Float]
        public let isManual: Bool
        public let createdAt: Double

        public init(id: Int64?, embedding: [Float], isManual: Bool, createdAt: Double) {
            self.id = id
            self.embedding = embedding
            self.isManual = isManual
            self.createdAt = createdAt
        }
    }

    public enum Admission: Equatable, Sendable {
        case add
        case addReplacing(id: Int64)
        case reject
    }

    /// Whether `newcomer` joins `existing` (one person's exemplars of one embedder), and which
    /// exemplar it displaces when the person is at the cap.
    public static func admit(
        _ newcomer: Exemplar, into existing: [Exemplar], maximum: Int = maximumPerPerson
    ) -> Admission {
        guard existing.count >= maximum else { return .add }
        let pool = existing + [newcomer]
        guard let victim = victim(in: pool.indices, of: pool, similarity: similarities(pool)), let id = pool[victim].id
        else { return .reject }
        return .addReplacing(id: id)
    }

    /// The exemplars a person is matched by when they hold more than the cap, as two people
    /// merged in People do (each side keeps its own up to the cap, so undoing the merge gives
    /// both back): the same rule as admission, applied until `maximum` remain.
    public static func selection(_ exemplars: [Exemplar], maximum: Int = maximumPerPerson) -> [Exemplar] {
        let similarity = similarities(exemplars)
        var remaining = Array(exemplars.indices)
        while remaining.count > maximum, let victim = victim(in: remaining, of: exemplars, similarity: similarity) {
            remaining.removeAll { $0 == victim }
        }
        return remaining.map { exemplars[$0] }
    }

    /// The exemplar of `pool` (indices into `exemplars`) to drop: the most redundant (most
    /// similar to another in the pool), the older of equals, and an automatic one while any
    /// remains, so a voice named by hand never goes for a confirmed automatic one. The newcomer
    /// (no id) counts as the newest.
    private static func victim<Pool: Collection<Int>>(
        in pool: Pool, of exemplars: [Exemplar], similarity: [[Float]]
    ) -> Int? {
        let automatic = pool.filter { !exemplars[$0].isManual }
        let evictable = automatic.isEmpty ? Array(pool) : automatic
        let redundancy = Dictionary(uniqueKeysWithValues: evictable.map { index in
            (index, pool.filter { $0 != index }.map { similarity[index][$0] }.max() ?? -1)
        })
        return evictable.max { lhs, rhs in
            let (left, right) = (redundancy[lhs] ?? -1, redundancy[rhs] ?? -1)
            if left != right { return left < right }
            // Equally redundant: the older one goes (the newcomer is the newest).
            return age(exemplars[lhs]) > age(exemplars[rhs])
        }
    }

    /// Pairwise cosine similarity; -1 where it is undefined.
    private static func similarities(_ exemplars: [Exemplar]) -> [[Float]] {
        exemplars.map { lhs in
            exemplars.map { rhs in SpeakerVoiceVector.cosineSimilarity(lhs.embedding, rhs.embedding) ?? -1 }
        }
    }

    private static func age(_ exemplar: Exemplar) -> Double {
        exemplar.id == nil ? .infinity : exemplar.createdAt
    }
}

/// Matches a meeting speaker's voice against enrolled people. Pure: no storage, no logging.
/// Cosine similarity, threshold and margin follow upstream PR #782 (MIT); they are starting
/// values, not yet tuned on real meetings.
public enum SpeakerVoiceprintMatcher {
    /// Lowest score that names a speaker automatically when the candidates are the meeting's
    /// calendar people. FluidAudio's own in-meeting clustering merges far looser (cosine
    /// distance under 0.84); naming someone across meetings is a stronger claim.
    public static let autoThreshold: Float = 0.65
    /// Lowest score that names a speaker automatically when the meeting has no calendar people
    /// and every enrolled person is a candidate: more candidates, more chances of a wrong name.
    public static let openFieldAutoThreshold: Float = 0.75
    /// The best person must lead the runner-up by this much to be named automatically.
    public static let minimumMargin: Float = 0.10
    /// Lowest score offered as a suggestion; a suggestion changes nothing until confirmed.
    public static let suggestionThreshold: Float = 0.50

    public enum Field: Sendable {
        /// The meeting's calendar people.
        case attendees
        /// Everyone enrolled.
        case everyone
    }

    public struct Person: Equatable, Sendable {
        public let personID: String
        public let exemplars: [[Float]]

        public init(personID: String, exemplars: [[Float]]) {
            self.personID = personID
            self.exemplars = exemplars
        }
    }

    public enum Decision: Equatable, Sendable {
        case auto(personID: String, score: Float)
        case suggestion(personID: String, score: Float)
    }

    /// A speaker against a person: the best similarity over the person's exemplars, so each
    /// call condition a person was heard in counts on its own (`VoiceprintExemplars`).
    public static func score(_ centroid: [Float], exemplars: [[Float]]) -> Float? {
        exemplars.compactMap { SpeakerVoiceVector.cosineSimilarity(centroid, $0) }.max()
    }

    /// The bars a decision is held to.
    public struct Thresholds: Equatable, Sendable {
        public let auto: Float
        public let openFieldAuto: Float
        public let margin: Float
        public let suggestion: Float

        public init(auto: Float, openFieldAuto: Float, margin: Float, suggestion: Float) {
            self.auto = auto
            self.openFieldAuto = openFieldAuto
            self.margin = margin
            self.suggestion = suggestion
        }

        /// A live meeting's system-audio speakers at stop.
        public static let live = Thresholds(
            auto: autoThreshold, openFieldAuto: openFieldAutoThreshold, margin: minimumMargin, suggestion: suggestionThreshold
        )
    }

    /// The decision for one speaker. Each speaker is matched on its own, so a person the
    /// diarizer split into two clusters can name both.
    public static func decide(
        centroid: [Float], people: [Person], field: Field, thresholds: Thresholds = .live
    ) -> Decision? {
        guard SpeakerVoiceVector.isUsable(centroid) else { return nil }
        let scored = people
            .compactMap { person in score(centroid, exemplars: person.exemplars).map { (person.personID, $0) } }
            .sorted { $0.1 > $1.1 }
        guard let best = scored.first else { return nil }
        let threshold = field == .attendees ? thresholds.auto : thresholds.openFieldAuto
        let lead = best.1 - (scored.dropFirst().first?.1 ?? -1)
        if best.1 >= threshold, lead >= thresholds.margin { return .auto(personID: best.0, score: best.1) }
        if best.1 >= thresholds.suggestion { return .suggestion(personID: best.0, score: best.1) }
        return nil
    }
}
