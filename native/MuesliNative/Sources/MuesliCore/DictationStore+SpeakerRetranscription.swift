import Foundation
import SQLite3

/// Names kept across a re-transcription (voiceprints patch, S5). A re-transcription diarizes the
/// saved mono recording afresh and numbers its speakers anew, so the old rows no longer describe
/// the transcript. Their voices and people still say who spoke in this meeting.
extension DictationStore {
    /// Replaces the meeting's speaker rows with the re-transcription's (`observations`, keyed by
    /// the new transcript's labels, channel `mix`) and gives names back by voice. Candidates
    /// are the meeting's calendar people plus everyone its old rows named by hand or confirmed;
    /// a person's voices are their exemplars plus those old rows' voices. A strong match puts
    /// the name back as `auto` (marked, with undo, as a new voice match is), a weaker one is
    /// `suggested`; you are never a candidate. Reads the re-transcribed transcript from the
    /// meeting and writes back only renamed line prefixes.
    public func rerecordMeetingSpeakers(
        meetingID: Int64, observations: [MeetingSpeakerObservation], now: Date = Date()
    ) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.createSpeakerTables(db: db)
                let previous = try Self.speakerRows(meetingID: meetingID, db: db)
                var previousVoices: [String: [[Float]]] = [:]
                for row in previous where row.assignment == .manual || row.assignment == .confirmed {
                    guard let personID = row.personID else { continue }
                    let voice = try Self.speakerEmbedding(meetingID: meetingID, speakerKey: row.speakerKey, db: db)
                    previousVoices[personID, default: []].append(contentsOf: [voice].compactMap { $0 })
                }
                try Self.voiceExecute("DELETE FROM \(Self.meetingSpeakersTable) WHERE meeting_id = ?", [.integer(meetingID)], db: db)

                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                var recorded: [(MeetingSpeakerObservation, [String])] = []
                for observation in observations {
                    var seen = Set<String>()
                    let lineTimes = MeetingSpeakerRewrite.timestamps(of: observation.key, in: transcript)
                        .filter { seen.insert($0).inserted }
                    guard !lineTimes.isEmpty else { continue }
                    try Self.insertObservedSpeaker(observation, meetingID: meetingID, channel: Self.mixChannel,
                                                   lineTimes: lineTimes, now: now, db: db)
                    recorded.append((observation, lineTimes))
                }

                let me = try Self.selfPersonID(db: db)
                let attendees = try Self.calendarAttendees(meetingID: meetingID, db: db).union(previousVoices.keys)
                    .subtracting([me].compactMap { $0 })
                let enrolled = Dictionary(grouping: try Self.exemplarRows(db: db), by: \.personID)
                let field: SpeakerVoiceprintMatcher.Field = attendees.isEmpty ? .everyone : .attendees
                let candidateIDs = field == .attendees ? attendees : Set(enrolled.keys).subtracting([me].compactMap { $0 })
                let people = candidateIDs.sorted().compactMap { personID -> SpeakerVoiceprintMatcher.Person? in
                    let voices = (enrolled[personID]?.map(\.embedding) ?? []) + (previousVoices[personID] ?? [])
                    return voices.isEmpty ? nil : SpeakerVoiceprintMatcher.Person(personID: personID, exemplars: voices)
                }
                let named = try recognize(recorded, meetingID: meetingID, channel: Self.mixChannel, transcript: transcript,
                                          now: now, db: db, candidates: (people, field))
                if named != transcript { try writeTranscript(named, meetingID: meetingID, db: db) }
            }
        }
    }
}
