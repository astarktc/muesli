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
        #expect(result == """
        [10:00:00] You: Shall we start?
        [10:00:02] Ada Lovelace: Yes. Speaker 12: was my old label.
        [10:00:05] Speaker 12: Hello from twelve.
        [10:00:07] Ada Lovelace: Back to one.
        Speaker 1: an untimestamped line
        """)
    }

    @Test("a rewrite restricted to some lines leaves the other lines of a shared label alone, in the same second too")
    func rewriteOnlyLines() throws {
        let shared = "[10:00:00] Ada Lovelace: one\n[10:00:04] Ada Lovelace: two\n[10:00:04] Ada Lovelace: two\n[10:00:09] Ada Lovelace: three"
        let lines = MeetingSpeakerRewrite.lines(of: "Ada Lovelace", in: shared)
        #expect(lines.count == 4 && Set(lines).count == 4, "identical lines in one second are still told apart")
        let result = MeetingSpeakerRewrite.rewrite(shared, lines: [lines[2]], label: "Ada Lovelace", to: "Speaker 3")
        #expect(result.transcript == "[10:00:00] Ada Lovelace: one\n[10:00:04] Ada Lovelace: two\n[10:00:04] Speaker 3: two\n[10:00:09] Ada Lovelace: three")
        #expect(result.rewritten == [lines[2]])
        #expect(MeetingSpeakerRewrite.lines(of: "Speaker 3", in: result.transcript) == [lines[2]], "a relabelled line keeps its identity")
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

    @Test("ordinary text before a colon, and a word the transcript parser reads as a heading, is not a name label", arguments: [
        "the plan", "Summary", "Agenda item 3", "https", "Others", "Speaker 4", "Q3 Plan", "Ada van", "",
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

    private static let sameSecond = """
    [10:00:00] You: Shall we start?
    [10:00:02] Speaker 1: Yes.
    [10:00:02] Speaker 2: Agreed.
    [10:00:07] Speaker 1: Back to one.
    """

    /// Two speakers say the same thing in the same second.
    private static let echo = """
    [10:00:00] You: Shall we start?
    [10:00:02] Speaker 1: Yes.
    [10:00:02] Speaker 2: Yes.
    [10:00:07] Speaker 1: Back to one.
    """

    @Test("two speakers given one name are unnamed by their own lines, even identical ones in one second; an edit that makes those lines ambiguous gives them to no one")
    func sharedNameUndo() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: Self.echo)
        let person = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        func nameBoth() throws {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: person, nameLabel: "Ada Lovelace")
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 2", personID: person, nameLabel: "Ada Lovelace")
        }
        try nameBoth()
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 2")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
        [10:00:00] You: Shall we start?
        [10:00:02] Ada Lovelace: Yes.
        [10:00:02] Speaker 2: Yes.
        [10:00:07] Ada Lovelace: Back to one.
        """)
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.echo)

        // Edit Transcript deletes the first of the two identical lines: which speaker said the
        // one left can no longer be told, so neither keeps it.
        try nameBoth()
        var edited = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        edited.removeSubrange(try #require(edited.range(of: "[10:00:02] Ada Lovelace: Yes.\n")))
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: edited)
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.speakerKey) == ["Speaker 1"])
        #expect(rows.map(\.lineTimes) == [["10:00:07"]])
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
        [10:00:00] You: Shall we start?
        [10:00:02] Ada Lovelace: Yes.
        [10:00:07] Speaker 1: Back to one.
        """)
        #expect(throws: MeetingSpeakerNamingError.speakerNotFound) {
            try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 2")
        }
    }

    @Test("renaming from one line renames only the speaker that owns it, never another one sharing its name and second")
    func renameFromLine() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: Self.sameSecond)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        let grace = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 2", personID: ada, nameLabel: "Ada Lovelace")
        let named = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        // The bubble of "Agreed." (Speaker 2's line), as the transcript view finds it.
        let agreed = try #require(MeetingSpeakerRewrite.linesByMessage(in: named)[2])
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(MeetingSpeaker.owner(ofLabel: "Ada Lovelace", line: agreed, among: rows)?.speakerKey == "Speaker 2")
        #expect(MeetingSpeaker.owner(ofLabel: "Ada Lovelace", line: nil, among: rows) == nil, "no guess without a line")
        #expect(throws: MeetingSpeakerNamingError.ambiguousSpeaker) {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Ada Lovelace", personID: grace, nameLabel: "Grace Hopper")
        }

        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Ada Lovelace", at: agreed, personID: grace, nameLabel: "Grace Hopper")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
        [10:00:00] You: Shall we start?
        [10:00:02] Ada Lovelace: Yes.
        [10:00:02] Grace Hopper: Agreed.
        [10:00:07] Ada Lovelace: Back to one.
        """)
        #expect(throws: MeetingSpeakerNamingError.transcriptChanged, "a line read from an older transcript renames nothing") {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Ada Lovelace", at: agreed, personID: grace, nameLabel: "Grace Hopper")
        }
    }

    /// Writes the transcript column the way Send's receiver replaces a meeting: straight into
    /// `meetings`, past every store method of ours.
    private func replaceTranscriptDirectly(_ store: DictationStore, _ meetingID: Int64, _ transcript: String) throws {
        try store.withChatDatabase { db in
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "UPDATE meetings SET raw_transcript = ? WHERE id = ?", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, transcript, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_int64(statement, 2, meetingID)
            #expect(sqlite3_step(statement) == SQLITE_DONE)
        }
    }

    @Test("a Send Replace that brings the labels back leaves the speaker unnamed, with its lines")
    func sendReplaceRevertsName() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")

        try replaceTranscriptDirectly(store, meetingID, Self.transcript)
        let row = try #require(try store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.label == "Speaker 1" && row.personID == nil && row.assignment == nil)
        #expect(row.lineTimes == ["10:00:02", "10:00:07"])
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        #expect(try store.meeting(id: meetingID)?.rawTranscript.contains("[10:00:07] Ada Lovelace: Back to one.") == true)
    }

    @Test("Edit Transcript: a retyped line stays the speaker's, a relabelled speaker loses its name, a deleted one is gone")
    func editTranscript() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        let grace = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Grace Hopper"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 12", personID: grace, nameLabel: "Grace Hopper")
        let named = try #require(try store.meeting(id: meetingID)?.rawTranscript)

        // A typo fixed in Ada's last line; Grace's line given another name by hand.
        let edited = named
            .replacingOccurrences(of: "Ada Lovelace: Back to one.", with: "Ada Lovelace: Back to number one.")
            .replacingOccurrences(of: "Grace Hopper: Hello", with: "Alan Turing: Hello")
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: edited)
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.label) == ["Ada Lovelace", "Alan Turing"])
        #expect(rows.map(\.personID) == [ada, nil] && rows.map(\.assignment) == [.manual, nil])
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == """
        [10:00:00] You: Shall we start?
        [10:00:02] Speaker 1: Yes. Speaker 12: was my old label.
        [10:00:05] Alan Turing: Hello from twelve.
        [10:00:07] Speaker 1: Back to number one.
        Speaker 1: an untimestamped line
        """)

        // The relabelled line deleted: that speaker has no line left, and unnaming it fails.
        let unnamed = try #require(try store.meeting(id: meetingID)?.rawTranscript)
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: unnamed
            .replacingOccurrences(of: "[10:00:05] Alan Turing: Hello from twelve.\n", with: ""))
        #expect(try store.meetingSpeakers(meetingID: meetingID).map(\.speakerKey) == ["Speaker 1"])
        #expect(throws: MeetingSpeakerNamingError.speakerNotFound) {
            try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Speaker 12")
        }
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
