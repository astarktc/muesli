import Foundation
@testable import MuesliCore
import SQLite3
import Testing

/// Speaker names live in the transcript text (`[HH:mm:ss] <label>: <text>`) and in our own
/// `muesli_meeting_speakers` table. Names, voices and transcripts here are synthetic.
@Suite("Meeting speaker naming", .serialized)
struct MeetingSpeakerNamingTests {
    private static let transcript = """
    [10:00:00] You: Shall we start?
    [10:00:02] Speaker 1: Yes. Speaker 12: was my old label.
    [10:00:05] Speaker 12: Hello from twelve.
    [10:00:07] Speaker 1: Back to one.
    Speaker 1: an untimestamped line
    """

    // MARK: - Label rewrite

    @Test("relabelling Speaker 1 touches only its own line prefixes, never Speaker 12 or quoted text")
    func rewriteLinePrefixOnly() {
        let result = MeetingSpeakerRewrite.rewrite(Self.transcript, label: "Speaker 1", to: "Ada Lovelace")
        #expect(result.transcript == """
        [10:00:00] You: Shall we start?
        [10:00:02] Ada Lovelace: Yes. Speaker 12: was my old label.
        [10:00:05] Speaker 12: Hello from twelve.
        [10:00:07] Ada Lovelace: Back to one.
        Speaker 1: an untimestamped line
        """)
        #expect(result.rewritten == ["10:00:02", "10:00:07"])
    }

    @Test("a rewrite restricted to line times leaves the other lines of a shared label alone")
    func rewriteOnlyAtTimes() {
        let shared = "[10:00:00] Ada Lovelace: one\n[10:00:04] Ada Lovelace: two\n[10:00:09] Ada Lovelace: three"
        let result = MeetingSpeakerRewrite.rewrite(shared, label: "Ada Lovelace", to: "Speaker 3", onlyAt: ["10:00:04"])
        #expect(result.transcript == "[10:00:00] Ada Lovelace: one\n[10:00:04] Speaker 3: two\n[10:00:09] Ada Lovelace: three")
    }

    @Test("display names become name labels the transcript view accepts", arguments: [
        ("Ada Lovelace", "Ada Lovelace"),
        ("Lovelace, Ada", "Ada Lovelace"),
        ("grace hopper", "Grace Hopper"),
        ("Alan Turing (Contractor)", "Alan Turing"),
        ("ada.lovelace@example.test", "Ada Lovelace"),
        ("Ludwig van Beethoven", "Ludwig van Beethoven"),
        ("Maria Anna Walburga Ignatia Mozart", "Maria Anna Walburga Ignatia"),
    ])
    func nameLabels(displayName: String, expected: String) {
        #expect(MeetingSpeakerLabels.nameLabel(forDisplayName: displayName) == expected)
        #expect(MeetingSpeakerLabels.isNameLabel(expected))
    }

    @Test("ordinary text before a colon is not a name label", arguments: [
        "the plan", "Agenda item 3", "https", "Others", "Speaker 4", "Q3 Plan", "Ada van", "",
    ])
    func notNameLabels(text: String) {
        #expect(!MeetingSpeakerLabels.isNameLabel(text))
    }

    // MARK: - Store

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-speakers-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeMeeting(_ store: DictationStore, transcript: String = transcript) throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_000_000)
        return try store.insertMeeting(
            title: "Speakers", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: transcript, formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
    }

    @Test("naming a speaker rewrites its lines, records a manual link and adds the person once")
    func nameAndUnname() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        #expect(try store.meetingSpeakers(meetingID: meetingID).isEmpty)

        let person = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        #expect(try store.addMeetingSpeakerPerson(meetingID: meetingID, .existing(personID: person)) == person)
        #expect(try store.listMeetingParticipants(meetingID: meetingID).map(\.displayName) == ["Ada Lovelace"])

        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Ada Lovelace")
        let named = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        #expect(named.contains("[10:00:02] Ada Lovelace: Yes. Speaker 12: was my old label."))
        #expect(named.contains("[10:00:05] Speaker 12: Hello from twelve."))
        let row = try #require(try store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.speakerKey == "Speaker 1")
        #expect(row.label == "Ada Lovelace")
        #expect(row.personID == person)
        #expect(row.assignment == .manual)
        #expect(row.lineTimes == ["10:00:02", "10:00:07"])

        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.transcript)
        let unnamed = try #require(try store.meetingSpeakers(meetingID: meetingID).first)
        #expect(unnamed.personID == nil && unnamed.assignment == nil && unnamed.label == "Speaker 1")
    }

    @Test("two speakers given one name are unnamed separately, by their own lines")
    func sharedNameUnnamesOwnLines() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        let person = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Ada Lovelace")
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 12", personID: person, nameLabel: "Ada Lovelace")
        #expect(try MeetingSpeakerRewrite.timestamps(of: "Ada Lovelace", in: #require(try store.meeting(id: meetingID)?.rawTranscript)).count == 3)

        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 12")
        let transcript = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        #expect(transcript.contains("[10:00:05] Speaker 12: Hello from twelve."))
        #expect(MeetingSpeakerRewrite.timestamps(of: "Ada Lovelace", in: transcript) == ["10:00:02", "10:00:07"])
    }

    @Test("a meeting still recording cannot be renamed, and an invalid name is refused")
    func refusals() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        let person = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        #expect(throws: MeetingSpeakerNamingError.invalidName) {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Note: 3")
        }
        try store.updateMeetingStatus(id: meetingID, status: .recording)
        #expect(throws: MeetingSpeakerNamingError.meetingBusy) {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Ada Lovelace")
        }
    }
}
