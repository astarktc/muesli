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
                let candidates = try Self.retranscriptionCandidates(meetingID: meetingID, previous: previous, db: db)
                try Self.voiceExecute("DELETE FROM \(Self.meetingSpeakersTable) WHERE meeting_id = ?", [.integer(meetingID)], db: db)
                try Self.clearScanFailures(meetingID: meetingID, db: db)

                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                var recorded: [(MeetingSpeakerObservation, [MeetingSpeakerRewrite.LineRef])] = []
                for observation in observations {
                    let lineRefs = MeetingSpeakerRewrite.lines(of: observation.key, in: transcript)
                    guard !lineRefs.isEmpty else { continue }
                    try Self.insertObservedSpeaker(observation, meetingID: meetingID, channel: Self.mixChannel,
                                                   lineRefs: lineRefs, now: now, db: db)
                    recorded.append((observation, lineRefs))
                }

                let named = try recognize(recorded, meetingID: meetingID, channel: Self.mixChannel, transcript: transcript,
                                          now: now, db: db, candidates: candidates)
                if named != transcript { try writeTranscript(named, meetingID: meetingID, db: db) }
            }
        }
    }

    /// Who a re-transcribed meeting's voices may be: its calendar people plus everyone its
    /// `previous` rows named by hand or confirmed (everyone enrolled when that is no one),
    /// never you. Each is matched by at most `VoiceprintExemplars.maximumPerPerson` voices, picked
    /// by the admission rule (`VoiceprintExemplars.selection`) from all their exemplars, merged
    /// people's included, and those rows' voices together.
    static func retranscriptionCandidates(
        meetingID: Int64, previous: [MeetingSpeaker], db: OpaquePointer?
    ) throws -> (people: [SpeakerVoiceprintMatcher.Person], field: SpeakerVoiceprintMatcher.Field) {
        var previousVoices: [String: [VoiceprintExemplars.Exemplar]] = [:]
        for row in previous where row.assignment == .manual || row.assignment == .confirmed {
            guard let personID = row.personID,
                  let voice = try speakerEmbedding(meetingID: meetingID, speakerKey: row.speakerKey, db: db) else { continue }
            // Ranked as the newest voice, as an exemplar admitted now would be.
            previousVoices[personID, default: []].append(
                .init(id: nil, embedding: voice, isManual: row.assignment == .manual, createdAt: .infinity)
            )
        }
        let me = try selfPersonID(db: db)
        let attendees = try calendarAttendees(meetingID: meetingID, db: db).union(previousVoices.keys)
            .subtracting([me].compactMap { $0 })
        let stored = Dictionary(grouping: try exemplarRows(db: db), by: \.personID)
        let field: SpeakerVoiceprintMatcher.Field = attendees.isEmpty ? .everyone : .attendees
        let candidateIDs = field == .attendees ? attendees : Set(stored.keys).subtracting([me].compactMap { $0 })
        let people = candidateIDs.sorted().compactMap { personID -> SpeakerVoiceprintMatcher.Person? in
            let pool = (stored[personID]?.map(\.exemplar) ?? []) + (previousVoices[personID] ?? [])
            let voices = VoiceprintExemplars.selection(pool).map(\.embedding)
            return voices.isEmpty ? nil : SpeakerVoiceprintMatcher.Person(personID: personID, exemplars: voices)
        }
        return (people, field)
    }
}
