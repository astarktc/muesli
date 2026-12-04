import Foundation
@testable import MuesliCore
import Testing

/// Your own voice, and names kept across a re-transcription (voiceprints patch, S5). Names,
/// transcripts and vectors are synthetic.
@Suite("Meeting speaker own voice and re-transcription", .serialized)
struct MeetingSpeakerOwnVoiceTests {
    private typealias Voice = SpeakerVoiceprintMatcherTests

    private static let room = "[10:00:00] Local speaker 1: Me talking.\n[10:00:05] Local speaker 2: Partner talking."

    private func makeStore() throws -> DictationStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-own-voice-\(UUID().uuidString).db")
        let store = DictationStore(databaseURL: url)
        try store.migrateIfNeeded()
        return store
    }

    private func makeMeeting(_ store: DictationStore, transcript: String) throws -> Int64 {
        let start = Date(timeIntervalSince1970: 1_775_037_600)
        return try store.insertMeeting(
            title: "Synthetic", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(60),
            rawTranscript: transcript, formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
    }

    /// Records an in-room meeting's microphone speakers at stop; returns its id and transcript.
    private func recordRoom(_ store: DictationStore, me: [Float], partner: [Float]) throws -> (Int64, String) {
        let meetingID = try makeMeeting(store, transcript: "")
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: Self.room, channel: "mic", observations: [
            MeetingSpeakerObservation(key: "Local speaker 1", centroid: me, speechSeconds: 30),
            MeetingSpeakerObservation(key: "Local speaker 2", centroid: partner, speechSeconds: 30),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        return (meetingID, saved)
    }

    /// You, enrolled by "This is me" on an in-room speaker of a first meeting.
    private func enrollMe(_ store: DictationStore) throws -> String {
        let (first, _) = try recordRoom(store, me: Voice.voice(3), partner: Voice.voice(4))
        let me = try store.addMeetingSpeakerPerson(meetingID: first, .new(displayName: "Alex Example"))
        try store.setSelfPerson(me)
        try store.nameMeetingSpeaker(meetingID: first, label: "Local speaker 1", personID: me, nameLabel: "You")
        #expect(try store.meeting(id: first)?.rawTranscript == "[10:00:00] You: Me talking.\n[10:00:05] Local speaker 2: Partner talking.")
        #expect(try store.voiceprintCount(personID: me) == 1)
        return me
    }

    @Test("\"This is me\" needs you chosen: You is no name for anyone else")
    func youOnlyForYou() throws {
        let store = try makeStore()
        let (meetingID, _) = try recordRoom(store, me: Voice.voice(3), partner: Voice.voice(4))
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        #expect(throws: MeetingSpeakerNamingError.invalidName) {
            try store.nameMeetingSpeaker(meetingID: meetingID, label: "Local speaker 2", personID: ada, nameLabel: "You")
        }
    }

    @Test("at stop, an in-room speaker who sounds like you becomes You, marked auto; the others stay Local speaker N")
    func ownVoiceAtStop() throws {
        let store = try makeStore()
        let me = try enrollMe(store)
        let (meetingID, saved) = try recordRoom(store, me: Voice.voice(3, 0.9), partner: Voice.voice(4))
        #expect(saved == "[10:00:00] You: Me talking.\n[10:00:05] Local speaker 2: Partner talking.")
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.assignment) == [.auto, nil])
        #expect(rows.first?.personID == me)
        #expect(try store.voiceprintCount(personID: me) == 1, "an unconfirmed match adds no voice")

        try store.confirmMeetingSpeaker(meetingID: meetingID, speakerKey: "Local speaker 1", nameLabel: "You")
        #expect(try store.meetingSpeakerPeople(meetingID: meetingID).isEmpty, "confirming yourself adds no participant")
        try store.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: "Local speaker 1")
        #expect(try store.meeting(id: meetingID)?.rawTranscript == Self.room)
    }

    @Test("you are never matched as a remote speaker")
    func neverRemote() throws {
        let store = try makeStore()
        _ = try enrollMe(store)
        let meetingID = try makeMeeting(store, transcript: "")
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: "[10:00:00] Speaker 1: Echo of me.", observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(3, 0.95), speechSeconds: 30),
        ])
        #expect(saved == "[10:00:00] Speaker 1: Echo of me.")
        #expect(try store.meetingSpeakers(meetingID: meetingID).first?.assignment == nil)
    }

    @Test("after a re-transcription, a new speaker with a named speaker's voice gets the name back, marked auto")
    func reapplyAfterRetranscription() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: "")
        let live = "[10:00:00] Speaker 1: Hello.\n[10:00:04] Speaker 2: Hi there."
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: live, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Voice.voice(1), speechSeconds: 30),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        try store.forgetVoice(personID: ada)

        // The re-transcription numbered the voices the other way round.
        let retranscribed = "[00:00:00] Speaker 1: Hi there.\n[00:00:04] Speaker 2: Hello.\n[00:00:09] Speaker 2: Again."
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: retranscribed)
        try store.rerecordMeetingSpeakers(meetingID: meetingID, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(1, 0.85), speechSeconds: 30),
            MeetingSpeakerObservation(key: "Speaker 2", centroid: Voice.voice(0, 0.85), speechSeconds: 30),
        ])
        #expect(try store.meeting(id: meetingID)?.rawTranscript
            == "[00:00:00] Speaker 1: Hi there.\n[00:00:04] Ada Lovelace: Hello.\n[00:00:09] Ada Lovelace: Again.")
        let rows = try store.meetingSpeakers(meetingID: meetingID)
        #expect(rows.map(\.speakerKey) == ["Speaker 1", "Speaker 2"])
        #expect(rows.map(\.assignment) == [nil, .auto])
        #expect(rows.allSatisfy { $0.channel == "mix" })
    }

    @Test("after a re-transcription, a weaker likeness to a named speaker is only proposed")
    func proposeAfterRetranscription() throws {
        let store = try makeStore()
        let meetingID = try makeMeeting(store, transcript: "")
        let saved = try store.recordMeetingSpeakers(meetingID: meetingID, transcript: "[10:00:00] Speaker 1: Hello.", observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0), speechSeconds: 30),
        ])
        try store.updateMeetingTranscript(id: meetingID, rawTranscript: saved)
        let ada = try store.addMeetingSpeakerPerson(meetingID: meetingID, .new(displayName: "Ada Lovelace"))
        try store.nameMeetingSpeaker(meetingID: meetingID, label: "Speaker 1", personID: ada, nameLabel: "Ada Lovelace")
        try store.forgetVoice(personID: ada)

        try store.updateMeetingTranscript(id: meetingID, rawTranscript: "[00:00:00] Speaker 1: Hello.")
        try store.rerecordMeetingSpeakers(meetingID: meetingID, observations: [
            MeetingSpeakerObservation(key: "Speaker 1", centroid: Voice.voice(0, 0.55), speechSeconds: 30),
        ])
        #expect(try store.meeting(id: meetingID)?.rawTranscript == "[00:00:00] Speaker 1: Hello.")
        let row = try #require(try store.meetingSpeakers(meetingID: meetingID).first)
        #expect(row.assignment == .suggested && row.personID == ada)
    }
}
