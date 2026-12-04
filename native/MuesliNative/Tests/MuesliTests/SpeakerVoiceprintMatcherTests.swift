import Foundation
@testable import MuesliCore
import Testing

/// Synthetic vectors only: `voice(axis, similarity)` has cosine `similarity` with axis `axis`.
@Suite("Speaker voiceprint matcher")
struct SpeakerVoiceprintMatcherTests {
    static func voice(_ axis: Int, _ similarity: Float = 1, towards other: Int = 255) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = similarity
        vector[other] += (1 - similarity * similarity).squareRoot()
        return vector
    }

    private func person(_ id: String, _ exemplars: [[Float]]) -> SpeakerVoiceprintMatcher.Person {
        .init(personID: id, exemplars: exemplars)
    }

    @Test("a calendar attendee is named at 0.65 with a 0.10 lead, offered below, ignored under 0.50")
    func attendeeThresholds() {
        let people = [person("ada", [Self.voice(0)]), person("grace", [Self.voice(1)])]
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.70), people: people, field: .attendees)
            == .auto(personID: "ada", score: Self.similarity(0.70)))
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.60), people: people, field: .attendees)
            == .suggestion(personID: "ada", score: Self.similarity(0.60)))
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.45), people: people, field: .attendees) == nil)
    }

    @Test("two people who both sound close give a suggestion, not a name")
    func margin() {
        var both = [Float](repeating: 0, count: 256)
        both[0] = 0.72; both[1] = 0.66; both[255] = (1 - 0.72 * 0.72 - 0.66 * 0.66).squareRoot()
        let people = [person("ada", [Self.voice(0)]), person("grace", [Self.voice(1)])]
        guard case .suggestion(let id, _)? = SpeakerVoiceprintMatcher.decide(centroid: both, people: people, field: .attendees)
        else { Issue.record("expected a suggestion"); return }
        #expect(id == "ada")
    }

    @Test("without calendar people everyone is a candidate, at the stricter 0.75")
    func openField() {
        let people = [person("ada", [Self.voice(0)])]
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.70), people: people, field: .everyone)
            == .suggestion(personID: "ada", score: Self.similarity(0.70)))
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.80), people: people, field: .everyone)
            == .auto(personID: "ada", score: Self.similarity(0.80)))
    }

    @Test("a person scores by their best exemplar, so one call condition is enough")
    func bestExemplar() {
        // Ada heard on two different setups; today's call matches the second only.
        let ada = person("ada", [Self.voice(0), Self.voice(2)])
        #expect(SpeakerVoiceprintMatcher.decide(centroid: Self.voice(2, 0.90), people: [ada], field: .attendees)
            == .auto(personID: "ada", score: Self.similarity(0.90)))
    }

    @Test("a person the diarizer split in two names both clusters")
    func manyToOne() {
        let people = [person("ada", [Self.voice(0)])]
        let first = SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.9, towards: 254), people: people, field: .attendees)
        let second = SpeakerVoiceprintMatcher.decide(centroid: Self.voice(0, 0.8, towards: 253), people: people, field: .attendees)
        #expect(first == .auto(personID: "ada", score: Self.similarity(0.9)))
        #expect(second == .auto(personID: "ada", score: Self.similarity(0.8)))
    }

    /// The Float the matcher computes for a `voice(axis, s)` against its axis.
    static func similarity(_ value: Float) -> Float {
        SpeakerVoiceVector.cosineSimilarity(voice(0, value), voice(0)) ?? .nan
    }
}
