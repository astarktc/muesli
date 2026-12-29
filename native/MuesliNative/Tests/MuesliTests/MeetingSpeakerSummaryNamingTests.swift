import Foundation
@testable import MuesliCore
@testable import MuesliNativeApp
import Testing

/// Our speaker names beside upstream's own (its summary names speakers from the transcript, its
/// popover renames labels; both record that in `meeting_speaker_attributions`). Names, voices
/// and transcripts are synthetic.
@Suite("Speaker names beside upstream's summary naming", .serialized)
struct MeetingSpeakerSummaryNamingTests {
    private static let transcript = "[10:00:00] Speaker 1: Hello.\n[10:00:04] Speaker 2: Hi.\n[10:00:08] Speaker 3: Morning."

    private func makeStore() throws -> (DictationStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-summary-names-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return (store, url)
    }

    /// A finished meeting with three recorded voices.
    private func makeMeeting(_ store: DictationStore) throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_037_600)
        let id = try store.insertMeeting(
            title: "Synthetic", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: "", formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        let saved = try store.recordMeetingSpeakers(meetingID: id, transcript: Self.transcript, observations: (1...3).map {
            MeetingSpeakerObservation(key: "Speaker \($0)", centroid: SpeakerVoiceprintMatcherTests.voice($0), speechSeconds: 30)
        })
        try store.updateMeetingTranscript(id: id, rawTranscript: saved)
        return id
    }

    /// The transcript after a summary that is sure of `names` (label → name), as Re-summarize applies it.
    private func summarize(_ store: DictationStore, _ id: Int64, names: [String: String]) throws -> String {
        let transcript = try #require(try store.meeting(id: id)?.rawTranscript)
        let applied = MeetingSpeakerAttributionPipeline.applyLLMAttribution(
            payload: .init(speakers: names.map { .init(label: $0.key, name: $0.value, confidence: "high") }),
            rawTranscript: transcript,
            rosterEntries: [],
            existingAttributions: try store.listMeetingSpeakerAttributions(meetingID: id),
            closedLabels: try store.speakerLabelsClosedToSummary(meetingID: id)
        )
        try store.applyAutomaticSpeakerAttribution(
            meetingID: id, expectedRawTranscript: transcript, updatedRawTranscript: applied.updatedTranscript, attributions: applied.attributions
        )
        return try #require(try store.meeting(id: id)?.rawTranscript)
    }

    @Test("a summary never renames a speaker named by hand, and still names the others")
    func summaryKeepsNames() throws {
        let (store, _) = try makeStore()
        let id = try makeMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: id, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: id, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")

        let result = try summarize(store, id, names: ["Ada Lovelace": "Alan Turing", "Speaker 2": "Grace Hopper"])
        #expect(result == "[10:00:00] Ada Lovelace: Hello.\n[10:00:04] Grace Hopper: Hi.\n[10:00:08] Speaker 3: Morning.")
        #expect(try store.meetingSpeakers(meetingID: id).map(\.personID) == [ada, nil, nil])
    }

    @Test("a speaker the summary named can be named as a person, which frees the summary's name and teaches the voice")
    func namingAfterSummary() throws {
        let (store, _) = try makeStore()
        let id = try makeMeeting(store)
        _ = try summarize(store, id, names: ["Speaker 1": "Grace Hopper"])
        let ada = try store.addMeetingSpeakerPerson(meetingID: id, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: id, label: "Grace Hopper", personID: ada, nameLabel: "Ada Lovelace")
        #expect(try store.voiceprintCount(personID: ada) == 1)

        // Upstream's rename refuses a name its table still holds for another speaker.
        let renamed = try store.renameMeetingSpeaker(meetingID: id, currentLabel: "Speaker 2", newLabel: "Grace Hopper")
        #expect(renamed == "[10:00:00] Ada Lovelace: Hello.\n[10:00:04] Grace Hopper: Hi.\n[10:00:08] Speaker 3: Morning.")
    }

    @Test("a name from the Mac a meeting was sent from is kept; the summary may still revise its own")
    func summaryKeepsReceivedNames() throws {
        let (store, _) = try makeStore()
        let id = try makeMeeting(store)
        // As a send leaves it: the sender's names in the text, and nothing about who gave them.
        try store.updateMeetingTranscript(id: id, rawTranscript: Self.transcript.replacingOccurrences(of: "Speaker 1", with: "Ada Lovelace"))
        try store.deleteMeetingSpeakers(meetingID: id)

        _ = try summarize(store, id, names: ["Ada Lovelace": "Alan Turing", "Speaker 2": "Grace"])
        let result = try summarize(store, id, names: ["Ada Lovelace": "Alan Turing", "Grace": "Grace Hopper"])
        #expect(result == "[10:00:00] Ada Lovelace: Hello.\n[10:00:04] Grace Hopper: Hi.\n[10:00:08] Speaker 3: Morning.")
    }

    @Test("Not <name> takes the summary's name from that speaker only, and the next summary leaves it")
    func revertSummaryNameOfOneSpeaker() throws {
        let (store, _) = try makeStore()
        let id = try makeMeeting(store)
        _ = try summarize(store, id, names: ["Speaker 1": "Grace Hopper"])
        // The same name by hand for another cluster of the voice.
        let grace = try store.addMeetingSpeakerPerson(meetingID: id, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: id, label: "Speaker 2", personID: grace, nameLabel: "Grace Hopper")

        try store.revertSummaryName(meetingID: id, speakerKey: "Speaker 1", expecting: "Grace Hopper")
        let expected = "[10:00:00] Speaker 1: Hello.\n[10:00:04] Grace Hopper: Hi.\n[10:00:08] Speaker 3: Morning."
        #expect(try store.meeting(id: id)?.rawTranscript == expected)
        let other = try store.meetingSpeakers(meetingID: id)[1]
        #expect(other.personID == grace && other.assignment == .manual)
        #expect(try summarize(store, id, names: ["Speaker 1": "Alan Turing"]) == expected)
    }

    @Test("a received name that a resumed segment's summary also gave is kept in both segments")
    func summaryKeepsNameSharedAcrossSegments() throws {
        let (store, _) = try makeStore()
        let id = try makeMeeting(store)
        let resumed = "[10:00:00] Grace Hopper: Hello.\n\n— Resumed —\n\n[11:00:00] Grace Hopper: Again.\n[11:00:04] Speaker 2: Hi."
        try store.updateMeetingTranscript(id: id, rawTranscript: resumed)
        try store.deleteMeetingSpeakers(meetingID: id)
        try store.saveMeetingSpeakerAttributions(meetingID: id, attributions: [
            MeetingSpeakerAttribution(speakerKey: "Speaker 1", displayName: "Grace Hopper", source: .llmSummarizer),
        ])
        #expect(try summarize(store, id, names: ["Grace Hopper": "Alan Turing"]) == resumed)
    }

    @Test("upstream's rename and revert are refused while a speaker named by hand carries the label")
    @MainActor
    func labelWideChangesSpareNamedSpeakers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-label-wide-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("test.db"))
        try store.migrateIfNeeded()
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: makeTestConfigStore(supportDirectory: directory)
        )
        // A received meeting holds no speakers of ours until one is named here.
        let id = try makeMeeting(store)
        try store.deleteMeetingSpeakers(meetingID: id)
        _ = try summarize(store, id, names: ["Speaker 1": "Grace Hopper"])
        let grace = try store.addMeetingSpeakerPerson(meetingID: id, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: id, label: "Speaker 2", personID: grace, nameLabel: "Grace Hopper")
        let named = try store.meeting(id: id)?.rawTranscript

        await #expect(throws: MeetingSpeakerNamingError.ambiguousSpeaker) {
            _ = try await controller.rejectMeetingSpeakerAttribution(meetingID: id, currentLabel: "Grace Hopper", fallbackLabel: "Speaker 1")
        }
        await #expect(throws: MeetingSpeakerNamingError.ambiguousSpeaker) {
            _ = try await controller.renameMeetingSpeaker(meetingID: id, currentLabel: "Grace Hopper", newLabel: "Alan Turing")
        }
        #expect(try store.meeting(id: id)?.rawTranscript == named)
    }

    @Test("deleting a person in People deletes their voices, and those of a person merged into them")
    func deletePersonDeletesVoices() async throws {
        let (store, url) = try makeStore()
        let id = try makeMeeting(store)
        let email = "ada@example.test"
        var people: [String] = []
        for (speaker, source) in [("Speaker 1", "work"), ("Speaker 2", "home")] {
            let identifier = "manual:\(source)"
            try store.attachMeetingParticipant(meetingID: id, participant: .init(
                participantIdentifier: identifier, displayName: "Ada \(source.capitalized)", emailAddress: email))
            let person = try #require(try store.meetingSpeakerPeople(meetingID: id).first { $0.displayName == "Ada \(source.capitalized)" }?.personID)
            try store.nameMeetingSpeaker(meetingID: id, label: speaker, personID: person, nameLabel: "Ada \(source.capitalized)")
            people.append(person)
        }
        try store.mergeMeetingPeople(targetID: people[0], sourceID: people[1])
        try #require(try store.storedVoiceprintCount(personID: people[0]) == 2)

        #expect(try await GlobalSearchWorker(databaseURL: url, screenRoot: nil).deletePerson(id: people[0]))
        #expect(try people.map { try store.storedVoiceprintCount(personID: $0) } == [0, 0])
    }
}
