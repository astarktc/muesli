import Foundation
@testable import MuesliCore
import SQLite3
import Testing

/// Voices recorded at meeting stop, exemplars stored on confirmation, People merges, the purge
/// sweep and "Forget voice". Vectors, names and transcripts are synthetic.
@Suite("Meeting voiceprint store", .serialized)
struct MeetingVoiceprintStoreTests {
    private static let transcript = """
    [10:00:00] You: Morning.
    [10:00:02] Speaker 1: Hello from one.
    [10:00:05] Speaker 2: Hello from two.
    """

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-voiceprints-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeMeeting(_ store: DictationStore, transcript: String = "") throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_000_000)
        return try store.insertMeeting(
            title: "Voices", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: transcript, formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
    }

    /// A synthetic 256-d unit-ish vector pointing mostly along `axis`.
    static func voice(_ axis: Int, _ noise: Float = 0) -> [Float] {
        var vector = [Float](repeating: noise, count: 256)
        vector[axis] = 1
        return vector
    }

    /// Records a finished meeting with Speaker 1 (voice on axis 0, 30 s) and Speaker 2 (5 s).
    private func recordMeeting(_ store: DictationStore, voice: [Float] = voice(0)) throws -> Int64 {
        let meetingID = try makeMeeting(store)
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: Self.transcript, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: voice, speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Self.voice(1), speechSeconds: 5),
            MeetingSpeakerObservation(key: "Speaker 3", centroid: Self.voice(2), speechSeconds: 40),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        return meetingID
    }

    @Test("stop records each speaker with lines, with a voice only from 10 s of speech")
    func recordAtStop() throws {
        let store = try makeStore()
        let meetingID = try recordMeeting(store)
        let speakers = try store.meetingSpeakers(meetingID: meetingID)
        #expect(speakers.map(\.speakerKey) == ["Speaker 1", "Speaker 2"])
        #expect(speakers.map(\.hasVoice) == [true, false])
        #expect(speakers.map(\.lineTimes) == [["10:00:02"], ["10:00:05"]])
        #expect(speakers.allSatisfy { $0.channel == "system" && $0.assignment == nil })
    }

    @Test("a resumed meeting numbers its new call and in-room speakers on from the earlier ones, which keep their names")
    func resumeNumbersOn() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        // The first session: two in-room speakers, the first named by hand.
        let room = "[09:00:00] Local speaker 1: Before.\n[09:00:03] Local speaker 2: Also before."
        let first = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: room, channel: "mic", observations: [
            MeetingSpeakerObservation(key: "Local speaker 1", centroid: Self.voice(0), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Local speaker 2", centroid: Self.voice(1), speechSeconds: 30),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: first + "\n[09:00:06] Speaker 1: From the call.")
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Local speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        let prior = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        #expect(prior == "[09:00:00] Ada Lovelace: Before.\n[09:00:03] Local speaker 2: Also before.\n[09:00:06] Speaker 1: From the call.")

        // The resumed session numbers its speakers from 1 again, on both channels.
        try store.updateMeetingStatus(id: meetingID, status: .processing)
        var saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: """
            [10:00:02] Speaker 1: After one.
            [10:00:05] Speaker 2: After two.
            [10:00:07] Local speaker 1: Room after.
            [10:00:09] Local speaker 2: Room after, too.
            """, observations: [
                MeetingSpeakerObservation(key: "Speaker 1", centroid: nil, speechSeconds: 3),
                MeetingSpeakerObservation(key: "Speaker 2", centroid: nil, speechSeconds: 3),
            ])
        saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: saved, channel: "mic", observations: [
            MeetingSpeakerObservation(key: "Local speaker 1", centroid: Self.voice(2), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Local speaker 2", centroid: Self.voice(3), speechSeconds: 30),
        ])
        #expect(saved == """
            [10:00:02] Speaker 2: After one.
            [10:00:05] Speaker 3: After two.
            [10:00:07] Local speaker 3: Room after.
            [10:00:09] Local speaker 4: Room after, too.
            """)
        // Saved after the earlier sessions' transcript, as a resume does.
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: prior + "\n\n— Resumed —\n\n" + saved)
        try store.updateMeetingStatus(id: meetingID, status: .completed)
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.speakerKey) == ["Speaker 2", "Speaker 3", "Local speaker 1", "Local speaker 2", "Local speaker 3", "Local speaker 4"])
        #expect(rows.map(\.label) == ["Speaker 2", "Speaker 3", "Ada Lovelace", "Local speaker 2", "Local speaker 3", "Local speaker 4"])
        #expect(try store.voiceprintCount(personID: ada) == 1, "the first session's named voice is still Ada's")

        // Both sessions' in-room speakers stay apart: each is renamed and unnamed on its own lines.
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Local speaker 3", personID: ada, nameLabel: "Ada Lovelace")
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Local speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
            [09:00:00] Local speaker 1: Before.
            [09:00:03] Local speaker 2: Also before.
            [09:00:06] Speaker 1: From the call.

            — Resumed —

            [10:00:02] Speaker 2: After one.
            [10:00:05] Speaker 3: After two.
            [10:00:07] Ada Lovelace: Room after.
            [10:00:09] Local speaker 4: Room after, too.
            """)
        #expect(try store.voiceprintCount(personID: ada) == 1, "Ada's voice is now the second session's")
    }

    @Test("naming stores the speaker's voice as an exemplar; renaming moves it; unnaming removes it")
    func namingStoresExemplar() throws {
        let store = try makeStore()
        let meetingID = try recordMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        let grace = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Grace Hopper"))

        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 2", personID: ada, nameLabel: "Ada Lovelace")
        #expect(try store.voiceprintCount(personID: ada) == 0, "under 10 s of speech gives no voice")

        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        #expect(try store.voiceprintCount(personID: ada) == 1)

        let line = MeetingSpeakerRewrite.lines(of: "Ada Lovelace", in: try #require(store.meeting(id: meetingID)?.rawTranscript)).first
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Ada Lovelace", at: line, personID: grace, nameLabel: "Grace Hopper")
        #expect(try store.voiceprintCount(personID: ada) == 0)
        #expect(try store.voiceprintCount(personID: grace) == 1)

        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.voiceprintCount(personID: grace) == 0)
    }

    @Test("voices follow a People merge and its undo")
    func merges() throws {
        let store = try makeStore()
        let first = try recordMeeting(store)
        let second = try makeMeeting(store)
        try store.attachMeetingParticipant(meetingID: first, participant: .init(
            participantIdentifier: "contact:one", displayName: "Ada Lovelace", emailAddress: "ada@example.test"))
        try store.attachMeetingParticipant(meetingID: second, participant: .init(
            participantIdentifier: "email:ada@example.test", displayName: "Ada L", emailAddress: "ada@example.test"))
        let people = try store.meetingSpeakerPeople(meetingID: first) + store.meetingSpeakerPeople(meetingID: second)
        let source = try #require(people.first?.personID)
        let target = try #require(people.last?.personID)
        try store.nameMeetingSpeaker(meetingID: first, label: "Speaker 1", personID: source, nameLabel: "Ada Lovelace")

        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        #expect(try store.voiceprintCount(personID: target) == 1)
        #expect(try store.meetingSpeakers(meetingID: first).first?.personID == target)

        let merge = try #require(store.meetingPeopleMergeHistory().first)
        try store.undoMeetingPeopleMerge(id: merge.id)
        #expect(try store.voiceprintCount(personID: target) == 0)
        #expect(try store.voiceprintCount(personID: source) == 1)
    }

    @Test("two people merged at the cap are matched by 20 voices together, the undo gives each its own 20 back, and Forget names and deletes all 40")
    func mergeKeepsCap() throws {
        let store = try makeStore()
        func person(_ identifier: String, _ name: String) throws -> String {
            let meetingID = try makeMeeting(store)
            try store.attachMeetingParticipant(meetingID: meetingID, participant: .init(
                participantIdentifier: identifier, displayName: name, emailAddress: "ada@example.test"))
            return try #require(store.meetingSpeakerPeople(meetingID: meetingID).first?.personID)
        }
        @discardableResult
        func enrol(_ person: String, axis: Int) throws -> Int64 {
            let meetingID = try recordMeeting(store, voice: Self.voice(axis))
            _ = try store.addMeetingSpeakerPerson(meetingID: meetingID, .existing(personID: person))
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Ada Lovelace")
            return meetingID
        }
        let source = try person("contact:one", "Ada Lovelace")
        let target = try person("email:ada@example.test", "Ada L")
        for axis in 0..<20 { try enrol(source, axis: axis) }
        for axis in 20..<40 { try enrol(target, axis: axis) }
        #expect(try store.voiceprintCount(personID: source) == 20)

        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        #expect(try store.voiceprintCount(personID: target) == 20)
        let later = try makeMeeting(store)
        let matched = try store.withChatDatabase { db in
            try DictationStore.voiceCandidates(meetingID: later, ownVoice: false, db: db).people
        }
        #expect(matched.map(\.exemplars.count) == [20])
        let latest = try enrol(target, axis: 40)
        #expect(try store.voiceprintCount(personID: target) == 20)
        // Re-transcribing a meeting that named them matches them by 20 voices too, its own old
        // voice included among them, not added as a 21st.
        let retranscribed = try store.withChatDatabase { db in
            try DictationStore.retranscriptionCandidates(
                meetingID: latest, previous: DictationStore.speakerRows(meetingID: latest, db: db), db: db
            ).people
        }
        #expect(retranscribed.map(\.personID) == [target])
        #expect(retranscribed.map(\.exemplars.count) == [20])

        let merge = try #require(store.meetingPeopleMergeHistory().first)
        try store.undoMeetingPeopleMerge(id: merge.id)
        #expect(try store.voiceprintCount(personID: source) == 20)
        #expect(try store.voiceprintCount(personID: target) == 20)

        // Forget Voice on the merged person: the dialog's count is what it deletes.
        try store.mergeMeetingPeople(targetID: target, sourceID: source)
        #expect(try store.storedVoiceprintCount(personID: target) == 40)
        #expect(try store.forgetVoice(personID: target) == 40)
        #expect(try store.storedVoiceprintCount(personID: target) == 0)
    }

    @Test("the purge sweep drops a deleted meeting's speakers, and voices whose person is gone")
    func purgeSweep() throws {
        let store = try makeStore()
        let meetingID = try recordMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")

        try store.deleteMeeting(id: meetingID)
        #expect(try store.purgeOrphanedVoiceData() == (speakers: 2, voiceprints: 0))
        #expect(try store.meetingSpeakers(meetingID: meetingID).isEmpty)
        #expect(try store.voiceprintCount(personID: ada) == 1, "a person's voice outlives one meeting")

        try store.clearMeetings()
        #expect(try store.purgeOrphanedVoiceData() == (speakers: 0, voiceprints: 1))
    }

    /// Enrolls Ada (voice on axis 0) by naming Speaker 1 of a first meeting; returns her id.
    private func enrollAda(_ store: DictationStore) throws -> String {
        let first = try recordMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: first, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: first, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        return ada
    }

    private func recordLater(_ store: DictationStore, adaSimilarity: Float, invite ada: String?) throws -> (Int64, String) {
        let meetingID = try makeMeeting(store)
        if let ada {
            try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [.init(
                participantIdentifier: "email:ada@example.test", displayName: "Ada Lovelace",
                emailAddress: "ada@example.test", personID: ada)])
        }
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: Self.transcript, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: SpeakerVoiceprintMatcherTests.voice(0, adaSimilarity), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Self.voice(1), speechSeconds: 30),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        return (meetingID, saved)
    }

    @Test("a voice matching an invited person is named at stop, and becomes a voice only once confirmed")
    func autoNameAtStop() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let (meetingID, saved) = try recordLater(store, adaSimilarity: 0.9, invite: ada)
        #expect(saved == """
        [10:00:00] You: Morning.
        [10:00:02] Ada Lovelace: Hello from one.
        [10:00:05] Speaker 2: Hello from two.
        """)
        let row = try #require(store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.assignment == .auto && row.personID == ada && row.label == "Ada Lovelace")
        #expect(try store.voiceprintCount(personID: ada) == 1, "an unconfirmed match adds no voice")

        try store.confirmMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1", nameLabel: "Ada Lovelace")
        #expect(try store.meetingSpeakers(meetingID: meetingID).first?.assignment == .confirmed)
        #expect(try store.voiceprintCount(personID: ada) == 2)
    }

    @Test("a person the diarizer split in two names both clusters at one stop")
    func manyToOne() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let meetingID = try makeMeeting(store)
        try store.attachCalendarMeetingParticipants(meetingID: meetingID, participants: [.init(
            participantIdentifier: "email:ada@example.test", displayName: "Ada Lovelace",
            emailAddress: "ada@example.test", personID: ada)])
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: Self.transcript, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: SpeakerVoiceprintMatcherTests.voice(0, 0.9, towards: 254), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: SpeakerVoiceprintMatcherTests.voice(0, 0.8, towards: 253), speechSeconds: 30),
        ])
        #expect(saved == """
        [10:00:00] You: Morning.
        [10:00:02] Ada Lovelace: Hello from one.
        [10:00:05] Ada Lovelace: Hello from two.
        """)
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.assignment) == [.auto, .auto])
        #expect(rows.map(\.personID) == [ada, ada])
    }

    @Test("an invited meeting considers only its invitees; a meeting without invites considers everyone")
    func onlyInviteesAreCandidates() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let graceMeeting = try recordMeeting(store, voice: Self.voice(1))
        let grace = try store.addMeetingSpeakerPerson(meetingID: graceMeeting, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: graceMeeting, label: "Speaker 1", personID: grace, nameLabel: "Grace Hopper")

        let (invited, _) = try recordLater(store, adaSimilarity: 0.9, invite: ada)
        #expect(try store.meetingSpeakers(meetingID: invited).map(\.assignment) == [.auto, nil])
        let (uninvited, _) = try recordLater(store, adaSimilarity: 0.9, invite: nil)
        #expect(try store.meetingSpeakers(meetingID: uninvited).map(\.personID) == [ada, grace])
    }

    @Test("undoing an automatic name restores the label and does not offer the person again")
    func undoAutoName() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let (meetingID, _) = try recordLater(store, adaSimilarity: 0.9, invite: ada)
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.transcript)
        let row = try #require(store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.assignment == .rejected && row.personID == ada && !row.isNamed)
        #expect(try store.voiceprintCount(personID: ada) == 1)
    }

    @Test("without an invite the stricter bar leaves a 0.70 match as a suggestion, named once accepted")
    func suggestionWithoutInvite() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let (meetingID, saved) = try recordLater(store, adaSimilarity: 0.70, invite: nil)
        #expect(saved == Self.transcript)
        let row = try #require(store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.assignment == .suggested && row.personID == ada && row.label == "Speaker 1")
        #expect(try store.voiceprintCount(personID: ada) == 1)
        #expect(try store.meetingSpeakerPeople(meetingID: meetingID).isEmpty)

        try store.confirmMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1", nameLabel: "Ada Lovelace")
        #expect(try store.meeting(id: meetingID)?.rawTranscript.contains("[10:00:02] Ada Lovelace: Hello from one.") == true)
        #expect(try store.voiceprintCount(personID: ada) == 2)
        #expect(try store.meetingSpeakerPeople(meetingID: meetingID).map(\.personID) == [ada], "confirming joins the meeting's people")
    }

    @Test("confirming an automatic name joins the person to a meeting without an invite")
    func confirmAutoJoinsPeople() throws {
        let store = try makeStore()
        let ada = try enrollAda(store)
        let (meetingID, _) = try recordLater(store, adaSimilarity: 0.9, invite: nil)
        #expect(try store.meetingSpeakers(meetingID: meetingID).first?.assignment == .auto)
        #expect(try store.meetingSpeakerPeople(meetingID: meetingID).isEmpty)
        try store.confirmMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1", nameLabel: "Ada Lovelace")
        #expect(try store.meetingSpeakerPeople(meetingID: meetingID).map(\.personID) == [ada])
    }

    @Test("Forget voice deletes every exemplar of the person and keeps the names")
    func forgetVoice() throws {
        let store = try makeStore()
        let first = try recordMeeting(store)
        let second = try recordMeeting(store, voice: Self.voice(5))
        let ada = try store.addMeetingSpeakerPerson(meetingID: first, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: first, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        _ = try store.addMeetingSpeakerPerson(meetingID: second, .existing(personID: ada))
        try store.nameMeetingSpeaker(meetingID: second, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        #expect(try store.voiceprintCount(personID: ada) == 2)

        #expect(try store.forgetVoice(personID: ada) == 2)
        #expect(try store.voiceprintCount(personID: ada) == 0)
        #expect(try store.meetingSpeakers(meetingID: first).first?.label == "Ada Lovelace")
    }
}

@Suite("Voiceprint exemplar cap")
struct VoiceprintExemplarPolicyTests {
    private func exemplar(_ id: Int64?, _ axes: [Int: Float], manual: Bool = true, at createdAt: Double = 0) -> VoiceprintExemplars.Exemplar {
        var vector = [Float](repeating: 0, count: 8)
        for (axis, value) in axes { vector[axis] = value }
        return .init(id: id, embedding: vector, isManual: manual, createdAt: createdAt)
    }

    @Test("under the cap every exemplar is added")
    func underCap() {
        #expect(VoiceprintExemplars.admit(exemplar(nil, [0: 1]), into: [exemplar(1, [0: 1])], maximum: 2) == .add)
    }

    @Test("past the cap the most redundant exemplar goes, so each condition keeps one")
    func dropsMostRedundant() {
        // 2 and 3 are near-duplicates (one call setup); 1, the oldest, is another; the newcomer a third.
        let existing = [exemplar(1, [2: 1], at: 1), exemplar(2, [0: 1, 1: 0.1], at: 2), exemplar(3, [0: 1, 1: 0.12], at: 3)]
        #expect(VoiceprintExemplars.admit(exemplar(nil, [4: 1]), into: existing, maximum: 3) == .addReplacing(id: 2))
    }

    @Test("of two near-duplicates the older one goes, so the voice stays current")
    func olderDuplicateGoes() {
        let existing = [exemplar(1, [0: 1], manual: false, at: 1), exemplar(2, [2: 1], manual: false, at: 2)]
        #expect(VoiceprintExemplars.admit(exemplar(nil, [0: 1, 1: 0.01], manual: false), into: existing, maximum: 2) == .addReplacing(id: 1))
        #expect(VoiceprintExemplars.admit(exemplar(nil, [0: 1], manual: false), into: existing, maximum: 2) == .addReplacing(id: 1))
    }

    @Test("over the cap, as after a merge, the admission rule picks who stays")
    func selectionOverCap() {
        let merged = [
            exemplar(1, [0: 1], at: 1), exemplar(2, [0: 1, 1: 0.01], at: 2),
            exemplar(3, [4: 1], manual: false, at: 3), exemplar(4, [4: 1, 5: 0.01], manual: false, at: 4),
            exemplar(5, [6: 1], manual: false, at: 5),
        ]
        // The automatic near-duplicates go, older first; the manual pair stays though more alike.
        #expect(VoiceprintExemplars.selection(merged, maximum: 3).map(\.id) == [1, 2, 5])
        #expect(VoiceprintExemplars.selection(merged, maximum: 5) == merged)
    }

    @Test("an exemplar named by hand is never dropped for one from a confirmed automatic match")
    func manualOutranksAutomatic() {
        let allManual = [exemplar(1, [0: 1], at: 1), exemplar(2, [0: 1, 1: 0.01], at: 2)]
        #expect(VoiceprintExemplars.admit(exemplar(nil, [4: 1], manual: false), into: allManual, maximum: 2) == .reject)

        let mixed = [exemplar(1, [0: 1], at: 1), exemplar(2, [0: 1, 1: 0.01], at: 2), exemplar(3, [4: 1], manual: false, at: 3)]
        // The manual pair is the most redundant, yet only the automatic exemplars compete.
        #expect(VoiceprintExemplars.admit(exemplar(nil, [5: 1], manual: false), into: mixed, maximum: 3) == .addReplacing(id: 3))
        #expect(VoiceprintExemplars.admit(exemplar(nil, [5: 1], manual: true), into: mixed, maximum: 3) == .addReplacing(id: 3))
        #expect(VoiceprintExemplars.admit(exemplar(nil, [4: 1, 5: 0.01], manual: false), into: mixed, maximum: 3) == .addReplacing(id: 3))
    }
}
