import Foundation
@testable import MuesliCore
@testable import MuesliNativeApp
import Testing

/// The backfill over past meetings' saved recordings: align the diarized mix to the labels the
/// live transcript already has, then propose names for review. Transcripts, times and vectors
/// are synthetic.
@Suite("Meeting speaker aligner")
struct MeetingSpeakerAlignerTests {
    private static let utc = TimeZone(identifier: "UTC")!

    /// 10:00:00 UTC on 2026-04-01.
    private static let start = Date(timeIntervalSince1970: 1_775_037_600)

    private func segment(_ cluster: String, _ start: Double, _ end: Double) -> MeetingSpeakerAligner.Segment {
        .init(cluster: cluster, start: start, end: end)
    }

    @Test("each label takes the cluster that speaks during its lines; unattributed lines only bound the others")
    func alignsByOverlap() {
        let transcript = """
        [10:00:00] You: Morning.
        [10:00:10] Speaker 1: Hello, long answer.
        [10:00:30] You: Right.
        [10:00:40] Others: (unattributed)
        [10:00:50] Speaker 1: More.
        """
        // A is the microphone voice, B the remote one; B also speaks under the Others line.
        let segments = [segment("A", 0, 9), segment("B", 10, 29), segment("A", 30, 39),
                        segment("B", 40, 48), segment("B", 50, 70)]
        let matches = MeetingSpeakerAligner.align(transcript: transcript, timelineStart: Self.start,
                                                  segments: segments, timeZone: Self.utc)
        #expect(matches == [
            "You": .init(cluster: "A", overlapSeconds: 18),
            // 10–29 and 50–70: the last line runs at most a minute.
            "Speaker 1": .init(cluster: "B", overlapSeconds: 39),
        ])
    }

    @Test("line times count from the meeting's start on the wall clock, across midnight")
    func acrossMidnight() {
        let start = Self.start.addingTimeInterval(14 * 3600 - 10) // 23:59:50
        let transcript = "[23:59:55] Speaker 1: Before midnight.\n[00:00:20] Speaker 2: After midnight."
        let segments = [segment("x", 5, 29), segment("y", 30, 50)]
        let matches = MeetingSpeakerAligner.align(transcript: transcript, timelineStart: start,
                                                  segments: segments, timeZone: Self.utc)
        #expect(matches["Speaker 1"]?.cluster == "x")
        #expect(matches["Speaker 2"]?.cluster == "y")
    }

    @Test("a label split between two clusters, or sharing its cluster with another label, gets none")
    func ambiguousLabelsGetNoCluster() {
        let transcript = """
        [10:00:00] Speaker 1: Half one voice, half another.
        [10:00:20] Speaker 2: Mine.
        [10:00:40] Speaker 3: Also the diarizer's same cluster as two.
        [10:01:00] Others: end
        """
        let segments = [segment("p", 0, 10), segment("q", 10, 20), segment("r", 20, 40), segment("r", 40, 58)]
        let matches = MeetingSpeakerAligner.align(transcript: transcript, timelineStart: Self.start,
                                                  segments: segments, timeZone: Self.utc)
        #expect(matches["Speaker 1"] == nil, "10 s of p and 10 s of q: no majority")
        #expect(matches["Speaker 2"] == nil && matches["Speaker 3"] == nil,
                "r is half Speaker 2 and half Speaker 3, so its voice is neither's")
    }
}

@Suite("Speaker backfill one-on-one bootstrap")
struct SpeakerBackfillOneOnOneTests {
    @Test("one invitee besides you and one remote speaker label propose that invitee")
    func proposesTheOtherPerson() {
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me", "ada"], selfPersonID: "me", labels: ["You", "Speaker 1", "Others"]) == "ada")
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["ada", "ada"], selfPersonID: "me", labels: ["Speaker 1"]) == "ada",
                "an invite that lists only the other person is still one-on-one")
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me", "ada"], selfPersonID: "me", labels: ["Speaker 1", "Local speaker 1", "Local speaker 2"]) == "ada",
                "in-room speakers on the microphone are not remote")
    }

    @Test("more invitees, more remote labels, or no remote label propose nobody")
    func otherwiseNobody() {
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me", "ada", "grace"], selfPersonID: "me", labels: ["Speaker 1"]) == nil)
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me", "ada"], selfPersonID: "me", labels: ["Speaker 1", "Speaker 2"]) == nil)
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me", "ada"], selfPersonID: "me", labels: ["You", "Others"]) == nil)
        #expect(SpeakerBackfillPolicy.oneOnOnePerson(
            attendees: ["me"], selfPersonID: "me", labels: ["Speaker 1"]) == nil)
    }
}

@Suite("Speaker backfill voice proposals")
struct SpeakerBackfillVoiceProposalTests {
    private let people = [
        SpeakerVoiceprintMatcher.Person(personID: "ada", exemplars: [SpeakerVoiceprintMatcherTests.voice(0)]),
        SpeakerVoiceprintMatcher.Person(personID: "grace", exemplars: [SpeakerVoiceprintMatcherTests.voice(1)]),
    ]

    private func proposal(_ similarity: Float, _ field: SpeakerVoiceprintMatcher.Field = .attendees) -> SpeakerBackfillPolicy.VoiceProposal? {
        SpeakerBackfillPolicy.voiceProposal(
            centroid: SpeakerVoiceprintMatcherTests.voice(0, similarity), people: people, field: field)
    }

    @Test("a match that would name a live speaker is proposed checked")
    func strongIsChecked() {
        #expect(proposal(0.70) == .init(personID: "ada", score: SpeakerVoiceprintMatcherTests.similarity(0.70), isChecked: true))
        #expect(proposal(0.80, .everyone)?.isChecked == true)
    }

    @Test("weaker matches are offered unchecked, down to the mix's lower floor")
    func weakerIsUnchecked() {
        #expect(proposal(0.60)?.isChecked == false)
        #expect(proposal(0.70, .everyone)?.isChecked == false)
        #expect(proposal(0.45) == .init(personID: "ada", score: SpeakerVoiceprintMatcherTests.similarity(0.45), isChecked: false),
                "0.45 is no live suggestion, but a saved mix scores lower")
        #expect(proposal(0.35) == nil)
    }
}

/// The backfill's store side: which meetings it takes, the rows and proposals it writes, and
/// review (accept, reject, undo per meeting). Nothing is named without an accept.
@Suite("Speaker backfill store", .serialized)
struct SpeakerBackfillStoreTests {
    private typealias Voice = SpeakerVoiceprintMatcherTests

    private static let oneOnOne = """
    [10:00:00] You: Morning, Ada.
    [10:00:04] Speaker 1: Morning.
    [10:00:09] Others: (crosstalk)
    [10:00:12] Speaker 1: Shall we?
    """

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-backfill-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeMeeting(
        _ store: DictationStore, transcript: String, recording: String? = "/tmp/synthetic-recording.wav",
        invite: [(String, String)] = []
    ) throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_037_600)
        let id = try store.insertMeeting(
            title: "Synthetic", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: transcript, formattedNotes: "", micAudioPath: nil, systemAudioPath: nil,
            savedRecordingPath: recording
        )
        if !invite.isEmpty {
            try store.attachCalendarMeetingParticipants(meetingID: id, participants: invite.map { name, email in
                MeetingParticipantDraft(participantIdentifier: "email:\(email)", displayName: name, emailAddress: email)
            })
        }
        return id
    }

    private func person(_ store: DictationStore, _ meetingID: Int64, _ name: String) throws -> String {
        try #require(store.meetingSpeakerPeople(meetingID: meetingID).first { $0.displayName == name }?.personID)
    }

    private static let me = ("Alex Example", "alex@example.test")
    private static let ada = ("Ada Lovelace", "ada@example.test")
    private static let grace = ("Grace Hopper", "grace@example.test")

    /// A one-on-one with Ada, you set as yourself, its speakers recorded from the saved mix.
    private func backfilledOneOnOne(_ store: DictationStore, adaVoice: [Float] = Voice.voice(0)) throws -> (Int64, me: String, ada: String) {
        let meetingID = try makeMeeting(store, transcript: Self.oneOnOne, invite: [Self.me, Self.ada])
        let me = try person(store, meetingID, Self.me.0)
        try store.setSelfPerson(me)
        try record(store, meetingID, observations: [
            MeetingSpeakerObservation(key: "You", centroid: Voice.voice(3), speechSeconds: 20),
            MeetingSpeakerObservation(key: "Speaker 1", centroid: adaVoice, speechSeconds: 30),
        ])
        return (meetingID, me, try person(store, meetingID, Self.ada.0))
    }

    /// Scans a queued meeting as the backfill does: its voices aligned to the meeting as queued.
    private func record(_ store: DictationStore, _ meetingID: Int64, observations: [MeetingSpeakerObservation]) throws {
        let queued = try #require(try store.speakerBackfillQueue().first { $0.meetingID == meetingID })
        #expect(try store.recordBackfillSpeakers(queued, scan: .voices(observations)) == .recorded)
    }

    private func proposal(_ store: DictationStore, _ meetingID: Int64, _ key: String) throws -> SpeakerBackfillProposal? {
        try store.speakerBackfillReview().first { $0.meetingID == meetingID && $0.speakerKey == key }
    }

    @Test("the queue takes meetings with a recording and generic labels; no recording, names, rows or deletion keep one out")
    func queue() throws {
        let store = try makeStore()
        let eligible = try makeMeeting(store, transcript: Self.oneOnOne)
        let inRoom = try makeMeeting(store, transcript: "[10:00:00] Local speaker 1: Hi.\n[10:00:03] Local speaker 2: Hello.")
        _ = try makeMeeting(store, transcript: Self.oneOnOne, recording: nil)
        _ = try makeMeeting(store, transcript: "[10:00:00] You: Hi.\n[10:00:02] Others: Hello.")
        _ = try makeMeeting(store, transcript: Self.oneOnOne + "\n[10:00:20] Ada Lovelace: Named already.")
        let deleted = try makeMeeting(store, transcript: Self.oneOnOne)
        try store.deleteMeeting(id: deleted)
        let voiced = try makeMeeting(store, transcript: Self.oneOnOne)
        _ = try store.recordMeetingSpeakers(meetingID: voiced, transcript: Self.oneOnOne, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: nil, speechSeconds: 3),
        ])

        #expect(try store.speakerBackfillQueue().map(\.meetingID) == [eligible, inRoom])
        try record(store, eligible, observations: [])
        #expect(try store.speakerBackfillQueue().map(\.meetingID) == [inRoom], "a processed meeting is not taken again")
    }

    @Test("a meeting whose speaker rows all went stale under a replaced transcript is queued and backfilled again")
    func staleRowsAreQueuedAgain() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: Self.oneOnOne)
        try record(store, meetingID, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
        ])
        #expect(try store.speakerBackfillQueue().isEmpty)

        // A Replace from the other Mac brings a transcript none of the rows' lines are in.
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: "[11:00:00] Speaker 1: New words.\n[11:00:04] Speaker 2: Another voice.")
        #expect(try store.meetingSpeakers(meetingID: meetingID).isEmpty)
        #expect(try store.speakerBackfillQueue().map(\.meetingID) == [meetingID])
        try record(store, meetingID, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Voice.voice(1), speechSeconds: 30),
        ])
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.speakerKey) == ["Speaker 1", "Speaker 2"])
        #expect(rows.map(\.lineTimes) == [["11:00:00"], ["11:00:04"]])
        #expect(rows.allSatisfy { $0.hasVoice })
    }

    @Test("voices aligned to a transcript or recording that changed during the scan are not written; the meeting is aligned again")
    func changedDuringScan() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: "[10:00:00] Speaker 1: One.\n[10:00:05] Speaker 2: Two.")
        let voices = [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Voice.voice(1), speechSeconds: 30),
        ]
        let scanned = try #require(try store.speakerBackfillQueue().first)
        // Edit Transcript swaps who said what while the recording is diarized.
        let edited = "[10:00:00] Speaker 2: One.\n[10:00:05] Speaker 1: Two."
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: edited)
        #expect(try store.recordBackfillSpeakers(scanned, scan: .voices(voices)) == .changed)
        #expect(try store.meetingSpeakers(meetingID: meetingID).isEmpty)

        let requeued = try #require(try store.speakerBackfillQueue().first)
        #expect(requeued.transcript == edited)
        try store.updateMeetingSavedRecordingPath(id: meetingID, path: "/tmp/another-recording.wav")
        #expect(try store.recordBackfillSpeakers(requeued, scan: .voices(voices)) == .changed, "another recording, other voices")

        let current = try #require(try store.speakerBackfillQueue().first)
        // Aligned again to the edited lines: Speaker 2 now speaks first, in voice 0.
        #expect(try store.recordBackfillSpeakers(current, scan: .voices([
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Voice.voice(0), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(1), speechSeconds: 30),
        ])) == .recorded)
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.speakerKey) == ["Speaker 1", "Speaker 2"])
        #expect(rows.map(\.lineTimes) == [["10:00:05"], ["10:00:00"]])
        #expect(try store.recordBackfillSpeakers(current, scan: .voices(voices)) == .notQueued)
    }

    @Test("a failed scan offers what the labels allow and stays queued, and its retry enrols an accepted speaker's voice")
    func failedScanIsRetried() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: Self.oneOnOne, invite: [Self.me, Self.ada])
        let me = try person(store, meetingID, Self.me.0)
        let ada = try person(store, meetingID, Self.ada.0)
        try store.setSelfPerson(me)
        let first = try #require(try store.speakerBackfillQueue().first)
        #expect(try store.recordBackfillSpeakers(first, scan: .failed) == .recorded)
        #expect(try proposal(store, meetingID, "Speaker 1")?.personID == ada, "the one-on-one needs no voice")
        #expect(try store.speakerBackfillQueue().map(\.meetingID) == [meetingID], "a failed scan is taken again")

        try store.acceptMeetingSpeakerProposal(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.voiceprintCount(personID: ada) == 0)
        let retry = try #require(try store.speakerBackfillQueue().first)
        #expect(retry.alignmentTranscript == Self.oneOnOne, "aligned under the speakers' own labels, names aside")
        #expect(try store.recordBackfillSpeakers(retry, scan: .voices([
            MeetingSpeakerObservation(key: "You", centroid: Voice.voice(3), speechSeconds: 20),
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
        ])) == .recorded)
        #expect(try store.voiceprintCount(personID: ada) == 1, "the accepted speaker's voice is enrolled once heard")
        #expect(try proposal(store, meetingID, "You")?.personID == me)
        #expect(try store.speakerBackfillQueue().isEmpty)

        // A recording that never diarizes is given up after three tries, its labels kept.
        let broken = try makeMeeting(store, transcript: Self.oneOnOne)
        for _ in 0..<3 {
            let queued = try #require(try store.speakerBackfillQueue().first)
            #expect(queued.meetingID == broken)
            #expect(try store.recordBackfillSpeakers(queued, scan: .failed) == .recorded)
        }
        #expect(try store.speakerBackfillQueue().isEmpty)
        #expect(try store.meetingSpeakers(meetingID: broken).map(\.speakerKey) == ["Speaker 1"])
    }

    @Test("a one-on-one proposes its other invitee, checked, and your own voice; nothing changes until accepted")
    func oneOnOneProposal() throws {
        let store = try makeStore()
        let (meetingID, me, ada) = try backfilledOneOnOne(store)
        let review = try store.speakerBackfillReview()
        #expect(review.map(\.speakerKey) == ["Speaker 1", "You"])
        #expect(review.map(\.personID) == [ada, me])
        #expect(review.map(\.kind) == [.oneOnOne, .ownVoice])
        #expect(review.allSatisfy { $0.isChecked })
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.oneOnOne)
        #expect(try store.voiceprintCount(personID: ada) == 0)
    }

    @Test("accepting names the speaker's lines and enrols the voice; undo for the meeting puts both back")
    func acceptAndUndo() throws {
        let store = try makeStore()
        let (meetingID, me, ada) = try backfilledOneOnOne(store)
        try store.acceptMeetingSpeakerProposal(meetingID: meetingID, speakerKey: "Speaker 1")
        try store.acceptMeetingSpeakerProposal(meetingID: meetingID, speakerKey: "You")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
        [10:00:00] You: Morning, Ada.
        [10:00:04] Ada Lovelace: Morning.
        [10:00:09] Others: (crosstalk)
        [10:00:12] Ada Lovelace: Shall we?
        """)
        #expect(try store.voiceprintCount(personID: ada) == 1)
        #expect(try store.voiceprintCount(personID: me) == 1)
        #expect(try store.speakerBackfillReview().allSatisfy { $0.isApplied })

        try store.undoSpeakerBackfill(meetingID: meetingID)
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.oneOnOne)
        #expect(try store.voiceprintCount(personID: ada) == 0)
        #expect(try store.voiceprintCount(personID: me) == 0)
        let back = try #require(try proposal(store, meetingID, "Speaker 1"))
        #expect(!back.isApplied && !back.isChecked && back.personID == ada, "undone proposals return unchecked")
    }

    @Test("matching again after the one-on-ones proposes strong matches checked and weaker ones unchecked; a rejection stays")
    func phaseTwo() throws {
        let store = try makeStore()
        let invited = try makeMeeting(store, transcript: "[10:00:00] Speaker 1: One.\n[10:00:05] Speaker 2: Two.",
                                      invite: [Self.me, Self.ada, Self.grace])
        let uninvited = try makeMeeting(store, transcript: "[10:00:00] Speaker 1: One.\n[10:00:05] Speaker 2: Two.")
        try record(store, invited, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0, 0.9), speechSeconds: 30),
        ])
        try record(store, uninvited, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0, 0.7), speechSeconds: 30),
        ])
        #expect(try store.speakerBackfillReview().isEmpty, "no voices are enrolled yet")

        let (oneOnOne, _, ada) = try backfilledOneOnOne(store)
        try store.acceptMeetingSpeakerProposal(meetingID: oneOnOne, speakerKey: "Speaker 1")
        try store.refreshSpeakerBackfillProposals()
        let strong = try #require(try proposal(store, invited, "Speaker 1"))
        let weak = try #require(try proposal(store, uninvited, "Speaker 1"))
        #expect(strong.personID == ada && strong.kind == .voiceMatch && strong.isChecked)
        #expect(weak.personID == ada && !weak.isChecked, "0.70 without an invite is under the open field's 0.75")
        #expect(try store.meeting(id: invited)?.rawTranscript.contains("Ada") == false)

        try store.rejectSpeakerBackfillProposal(meetingID: uninvited, speakerKey: "Speaker 1")
        try store.refreshSpeakerBackfillProposals()
        #expect(try proposal(store, uninvited, "Speaker 1") == nil)
    }

    @Test("accepting or rejecting a proposal that changed since it was shown does nothing")
    func changedProposal() throws {
        let store = try makeStore()
        let (oneOnOne, _, ada) = try backfilledOneOnOne(store)
        try store.acceptMeetingSpeakerProposal(meetingID: oneOnOne, speakerKey: "Speaker 1")
        let group = try makeMeeting(store, transcript: "[10:00:00] Speaker 1: One.\n[10:00:05] Speaker 2: Two.")
        try record(store, group, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0, 0.7, towards: 5), speechSeconds: 30),
        ])
        try store.refreshSpeakerBackfillProposals()
        #expect(try proposal(store, group, "Speaker 1")?.personID == ada)

        // Ada's voice is forgotten and Grace's named elsewhere; Match again proposes Grace instead.
        try store.forgetVoice(personID: ada)
        let other = try makeMeeting(store, transcript: "[11:00:00] Speaker 1: Grace here.")
        try record(store, other, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(5), speechSeconds: 30),
        ])
        let grace = try store.addMeetingSpeakerPerson(meetingID: other, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: other, label: "Speaker 1", personID: grace, nameLabel: "Grace Hopper")
        try store.refreshSpeakerBackfillProposals()
        #expect(try proposal(store, group, "Speaker 1")?.personID == grace)

        // The review still showed Ada.
        #expect(throws: MeetingSpeakerNamingError.proposalChanged) {
            try store.acceptMeetingSpeakerProposal(meetingID: group, speakerKey: "Speaker 1", expecting: ada)
        }
        #expect(throws: MeetingSpeakerNamingError.proposalChanged) {
            try store.rejectSpeakerBackfillProposal(meetingID: group, speakerKey: "Speaker 1", expecting: ada)
        }
        let left = try #require(try proposal(store, group, "Speaker 1"))
        #expect(left.personID == grace && !left.isApplied, "Grace is neither named nor rejected")
        #expect(try store.voiceprintCount(personID: grace) == 1)
        #expect(try store.meeting(id: group)?.rawTranscript.contains("Grace") == false)
    }

    @Test("an in-room speaker of a past meeting who sounds like you is proposed as You")
    func inRoomOwnVoice() throws {
        let store = try makeStore()
        let (oneOnOne, me, _) = try backfilledOneOnOne(store)
        try store.acceptMeetingSpeakerProposal(meetingID: oneOnOne, speakerKey: "You")
        let room = try makeMeeting(store, transcript: "[10:00:00] Local speaker 1: Me.\n[10:00:04] Local speaker 2: Partner.")
        try record(store, room, observations: [
            MeetingSpeakerObservation(key: "Local speaker 1", centroid: Voice.voice(3, 0.9), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Local speaker 2", centroid: Voice.voice(4), speechSeconds: 30),
        ])
        let mine = try #require(try proposal(store, room, "Local speaker 1"))
        #expect(mine.personID == me && mine.kind == .ownVoiceInRoom && mine.isChecked)
        #expect(try proposal(store, room, "Local speaker 2") == nil)

        try store.acceptMeetingSpeakerProposal(meetingID: room, speakerKey: "Local speaker 1")
        #expect(try store.meeting(id: room)?.rawTranscript == "[10:00:00] You: Me.\n[10:00:04] Local speaker 2: Partner.")
    }

    @Test("you are proposed as the person on the most invites, until you choose")
    func selfPerson() throws {
        let store = try makeStore()
        #expect(try store.selfPerson() == nil)
        let first = try makeMeeting(store, transcript: "", invite: [Self.me, Self.ada])
        _ = try makeMeeting(store, transcript: "", invite: [Self.me, Self.grace])
        let me = try person(store, first, Self.me.0)
        #expect(try store.proposedSelfPerson()?.personID == me)
        let ada = try person(store, first, Self.ada.0)
        try store.setSelfPerson(ada)
        #expect(try store.selfPerson()?.personID == ada)
    }
}

/// What "Accept all checked" takes as the review reloads (after Match again, say).
@Suite("Speaker backfill checks")
struct SpeakerBackfillChecksTests {
    private func proposal(_ key: String, _ personID: String, checked: Bool, score: Double? = nil, applied: Bool = false) -> SpeakerBackfillProposal {
        SpeakerBackfillProposal(
            meetingID: 1, meetingTitle: "Synthetic", meetingStart: nil, speakerKey: key, label: key, personID: personID,
            personName: personID, score: score, kind: .voiceMatch, isChecked: checked, isApplied: applied,
            speechSeconds: 30, recordingPath: nil, sampleOffset: nil
        )
    }

    private func checkedKeys(_ checks: SpeakerBackfillChecks, _ proposals: [SpeakerBackfillProposal]) -> [String] {
        proposals.filter { checks.isChecked($0) }.map(\.speakerKey)
    }

    @Test("Alex's choice holds while a proposal stays; a proposal for someone else or a weaker match is unchecked again")
    func consentFollowsTheProposal() {
        var checks = SpeakerBackfillChecks()
        let first = [
            proposal("Speaker 1", "ada", checked: true, score: 0.8),
            proposal("Speaker 2", "grace", checked: true, score: 0.8),
            proposal("Speaker 3", "alan", checked: false, score: 0.55),
            proposal("Speaker 4", "ada", checked: true, score: 0.8),
        ]
        checks.load(first)
        #expect(checkedKeys(checks, first) == ["Speaker 1", "Speaker 2", "Speaker 4"])
        checks.set(first[1], checked: false)
        checks.set(first[2], checked: true)
        checks.load(first)
        #expect(checkedKeys(checks, first) == ["Speaker 1", "Speaker 3", "Speaker 4"], "choices survive a reload")

        // Match again: Speaker 1's voice now weakly suggests Grace, Speaker 4 still Ada but weaker,
        // Speaker 3 Alan a little stronger yet still unchecked by the store.
        let again = [
            proposal("Speaker 1", "grace", checked: false, score: 0.45),
            proposal("Speaker 2", "grace", checked: true, score: 0.8),
            proposal("Speaker 3", "alan", checked: false, score: 0.6),
            proposal("Speaker 4", "ada", checked: false, score: 0.6),
        ]
        checks.load(again)
        #expect(checkedKeys(checks, again) == ["Speaker 3"])

        let applied = [proposal("Speaker 3", "alan", checked: false, score: 0.6, applied: true)]
        checks.load(applied)
        #expect(checks.isEmpty)
    }
}

/// The backfill's run and a live meeting: the diarizer is never shared with a recording.
@Suite("Speaker backfill run")
struct SpeakerBackfillRunnerTests {
    @MainActor
    private final class World {
        var capturing = false
        var log: [String] = []
    }

    private func meeting(_ id: Int64) -> SpeakerBackfillMeeting {
        SpeakerBackfillMeeting(
            meetingID: id, title: "Synthetic", startTime: Date(timeIntervalSince1970: 0), recordingPath: "/tmp/synthetic.wav",
            transcript: "", timelineStart: Date(timeIntervalSince1970: 0), alignmentTranscript: ""
        )
    }

    @MainActor
    @Test("a recording that starts mid-scan stops the scan at the next window; the meeting is scanned again once it ends")
    func captureStartsMidScan() async throws {
        let world = World()
        let runner = SpeakerBackfillRunner(
            isCapturing: { world.capturing },
            waitWhileCapturing: {
                world.log.append("wait")
                world.capturing = false
            },
            scan: { meeting, progress in
                for window in 1...3 {
                    // As the diarizer does: progress after each window, then a cancellation check.
                    await progress(Double(window) / 3)
                    try Task.checkCancellation()
                    world.log.append("\(meeting.meetingID):\(window)")
                    // A meeting starts recording while the first meeting's first window is scanned.
                    if meeting.meetingID == 1, window == 1, !world.log.contains("wait") { world.capturing = true }
                }
                world.log.append("\(meeting.meetingID):done")
            },
            onProgress: { _ in },
            onMeetingDone: { world.log.append("next") }
        )
        try await runner.run([meeting(1), meeting(2)])
        #expect(world.log == ["1:1", "wait", "1:1", "1:2", "1:3", "1:done", "next", "2:1", "2:2", "2:3", "2:done", "next"])
    }
}
