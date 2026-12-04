import Foundation
import SQLite3

/// A past meeting the backfill can take: a saved recording to diarize and a live transcript
/// with generic labels to align it to.
public struct SpeakerBackfillMeeting: Equatable, Sendable {
    public let meetingID: Int64
    public let title: String
    public let startTime: Date
    public let recordingPath: String
    public let transcript: String
    /// Where the transcript's `[HH:mm:ss]` times count from: the meeting's start for a live
    /// meeting, local midnight for an imported recording (as the import formatted it).
    public let timelineStart: Date
}

/// What `recordBackfillSpeakers` did with a scanned meeting.
public enum SpeakerBackfillWrite: Equatable, Sendable {
    /// Rows and proposals written.
    case recorded
    /// The transcript or the recording changed since the meeting was queued, so the voices were
    /// aligned to lines that are no longer there: nothing written, and the meeting stays queued.
    /// Align again against the meeting as it is now (`speakerBackfillQueue`).
    case changed
    /// No longer the backfill's to take (it gained rows or a name, or it is busy or gone).
    case notQueued
}

/// One speaker of a past meeting the backfill proposes a person for, or applied.
public struct SpeakerBackfillProposal: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        /// Phase 1: the one invitee besides you of a one-on-one; no voice match.
        case oneOnOne
        /// Phase 2: a remote speaker whose voice matches an enrolled person.
        case voiceMatch
        /// Your own microphone lines ("You"): their voice becomes yours.
        case ownVoice
        /// An in-room speaker ("Local speaker N") whose voice matches yours, shown as "You".
        case ownVoiceInRoom
    }

    public let meetingID: Int64
    public let meetingTitle: String
    public let meetingStart: Date?
    public let speakerKey: String
    /// The label the transcript shows now.
    public let label: String
    public let personID: String
    public let personName: String?
    public let score: Double?
    public let kind: Kind
    /// Proposed checked: a one-on-one, your own lines, or a match that would name a live speaker.
    public let isChecked: Bool
    /// Accepted: the transcript shows the person.
    public let isApplied: Bool
    public let speechSeconds: Double
    /// The meeting's saved recording and where in it the speaker's longest line starts, to
    /// play a sample of the voice.
    public let recordingPath: String?
    public let sampleOffset: Double?

    public var id: String { "\(meetingID)|\(speakerKey)" }
}

/// The person who is "you" on this Mac, for the voiceprints patch.
public struct SpeakerSelfPerson: Equatable, Sendable {
    public let personID: String
    public let displayName: String
    /// Meetings whose calendar invite lists the person.
    public let meetingCount: Int
}

/// The backfill of past meetings (voiceprints patch, S4). It diarizes a saved recording only
/// for voices, aligns them to the labels the live transcript already has, writes a row per
/// label on channel `mix`, and proposes people for review. It never re-transcribes and never
/// touches a summary; only an accepted proposal changes a transcript.
extension DictationStore {
    static let speakerSelfTable = "muesli_speaker_self"

    // MARK: - You

    /// You, as chosen with `setSelfPerson` (merges resolved); nil until chosen or once the
    /// person is gone.
    public func selfPerson() throws -> SpeakerSelfPerson? {
        try withChatDatabase { db in
            guard let id = try Self.selfPersonID(db: db) else { return nil }
            return try Self.selfPersonSummary(id, db: db)
        }
    }

    /// Makes the person "you": their voice turns in-room speakers into "You", and they are
    /// never a remote speaker's candidate.
    public func setSelfPerson(_ personID: String, now: Date = Date()) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.createSpeakerTables(db: db)
                let resolved = try Self.resolvedPersonID(personID, db: db)
                guard try !Self.voiceRows("SELECT 1 FROM meeting_people WHERE id = ?", [.text(resolved)], db: db) { _ in true }.isEmpty
                else { throw MeetingSpeakerNamingError.personNotFound }
                try Self.voiceExecute("DELETE FROM \(Self.speakerSelfTable)", db: db)
                try Self.voiceExecute("INSERT INTO \(Self.speakerSelfTable) (person_id, updated_at) VALUES (?, ?)",
                                      [.text(resolved), .real(now.timeIntervalSince1970)], db: db)
            }
        }
    }

    /// The person on the most calendar invites: on your own Mac, almost always you.
    public func proposedSelfPerson() throws -> SpeakerSelfPerson? {
        try withChatDatabase { db in
            let top = try Self.voiceRows("""
                SELECT person_id FROM meeting_participants p JOIN meetings m ON m.id = p.meeting_id
                WHERE p.source = 'calendar' AND p.is_suppressed = 0 AND p.person_id IS NOT NULL AND m.deleted_at IS NULL
                GROUP BY person_id ORDER BY COUNT(DISTINCT p.meeting_id) DESC, MIN(p.meeting_id) LIMIT 1
                """, db: db) { $0.text(0) }.first ?? nil
            return try top.flatMap { try Self.selfPersonSummary(Self.resolvedPersonID($0, db: db), db: db) }
        }
    }

    // MARK: - Queue

    /// Past meetings to backfill, oldest first: not deleted, not recording or processing, with
    /// a saved recording path, at least one generic speaker label ("Speaker N", "Local speaker
    /// N"), no name label yet, and no speaker rows as its transcript has them now (live voices,
    /// or done by an earlier run; rows that all went stale under another writer do not count,
    /// as for every reader: `currentSpeakerRows`). Whether the recording file still exists is
    /// the caller's to check. With `meetingID`, that meeting as it is now, if it is queued.
    public func speakerBackfillQueue(meetingID: Int64? = nil) throws -> [SpeakerBackfillMeeting] {
        try withChatDatabase { db in
            let rows = try Self.voiceRows("""
                SELECT id, title, start_time, saved_recording_path, raw_transcript, source FROM meetings
                WHERE deleted_at IS NULL AND meeting_status NOT IN ('recording', 'processing')
                  AND saved_recording_path IS NOT NULL AND TRIM(saved_recording_path) != ''
                  \(meetingID == nil ? "" : "AND id = ?")
                ORDER BY julianday(start_time), id
                """, meetingID.map { [.integer($0)] } ?? [], db: db) { row in
                (row.int(0), row.text(1) ?? "", row.text(2) ?? "", row.text(3) ?? "", row.text(4) ?? "", row.text(5) ?? "")
            }
            return try rows.compactMap { id, title, start, path, transcript, source in
                guard try Self.isBackfillable(meetingID: id, transcript: transcript, db: db),
                      let startTime = Self.backfillDate(start) else { return nil }
                return SpeakerBackfillMeeting(
                    meetingID: id, title: title, startTime: startTime, recordingPath: path, transcript: transcript,
                    timelineStart: Self.timelineStart(startTime: startTime, source: source)
                )
            }
        }
    }

    /// The queue's test for one meeting's transcript: a generic label, no name label, and no
    /// speaker rows as the transcript has them now.
    private static func isBackfillable(meetingID: Int64, transcript: String, db: OpaquePointer?) throws -> Bool {
        let labels = MeetingSpeakerRewrite.speakerLines(in: transcript).map(\.label)
        guard labels.contains(where: MeetingSpeakerLabels.isDiarizedLabel),
              !labels.contains(where: MeetingSpeakerLabels.isNameLabel) else { return false }
        return try currentSpeakerRows(meetingID: meetingID, db: db).isEmpty
    }

    // MARK: - Recording a meeting's voices

    /// Writes a row on channel `mix` for each voice label of the meeting's transcript ("You"
    /// only with a voice), keyed and labelled as the transcript has it, with the voice aligned
    /// to it (`observations`, keyed by label, aligned to `meeting.transcript` from
    /// `meeting.recordingPath`), then proposes people for them. Renumbers nothing and changes no
    /// transcript. A meeting that gained rows or a name since it was queued is left alone.
    @discardableResult
    public func recordBackfillSpeakers(
        _ meeting: SpeakerBackfillMeeting, observations: [MeetingSpeakerObservation], now: Date = Date()
    ) throws -> SpeakerBackfillWrite {
        let meetingID = meeting.meetingID
        return try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.createSpeakerTables(db: db)
                // As every mutation does: rows that went stale are dropped first.
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                guard let transcript = try? Self.editableTranscript(meetingID: meetingID, db: db),
                      try Self.isBackfillable(meetingID: meetingID, transcript: transcript, db: db)
                else { return .notQueued }
                // The voices are keyed by the labels of the transcript they were aligned to, heard
                // in the recording that was diarized: against any other, a label could take
                // another speaker's voice.
                let recordingPath = try Self.voiceRows("SELECT saved_recording_path FROM meetings WHERE id = ?",
                                                       [.integer(meetingID)], db: db) { $0.text(0) }.first ?? nil
                guard transcript == meeting.transcript, recordingPath == meeting.recordingPath else { return .changed }
                let lines = MeetingSpeakerRewrite.speakerLines(in: transcript)
                let voices = Dictionary(observations.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                var labels: [String] = []
                for line in lines where MeetingSpeakerAligner.isVoiceLabel(line.label) && !labels.contains(line.label) {
                    labels.append(line.label)
                }
                for label in labels {
                    let observation = voices[label] ?? MeetingSpeakerObservation(key: label, centroid: nil, speechSeconds: 0)
                    let isYou = !MeetingSpeakerLabels.isDiarizedLabel(label)
                    if isYou, observation.centroid == nil || observation.speechSeconds < VoiceprintExemplars.minimumSpeechSeconds {
                        continue
                    }
                    try Self.insertObservedSpeaker(observation, meetingID: meetingID, channel: Self.mixChannel,
                                                   lineRefs: lines.filter { $0.label == label }.map(\.ref), now: now, db: db)
                }
                try Self.proposeBackfill(meetingID: meetingID, now: now, db: db)
                return .recorded
            }
        }
    }

    /// Proposes again for every backfilled meeting against the voices enrolled now (after
    /// accepting one-on-ones, say). Accepted, rejected and one-on-one proposals stay as they are.
    public func refreshSpeakerBackfillProposals(now: Date = Date()) throws {
        try withChatDatabase { db in
            guard try Self.speakerTableExists(db: db) else { return }
            try Self.voiceTransaction(db: db) {
                let meetings = try Self.voiceRows("""
                    SELECT DISTINCT s.meeting_id FROM \(Self.meetingSpeakersTable) s JOIN meetings m ON m.id = s.meeting_id
                    WHERE s.channel = ? AND m.deleted_at IS NULL
                    """, [.text(Self.mixChannel)], db: db) { $0.int(0) }
                for meetingID in meetings {
                    try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                    try Self.proposeBackfill(meetingID: meetingID, now: now, db: db)
                }
            }
        }
    }

    // MARK: - Review

    /// Every pending and accepted proposal of backfilled meetings, oldest meeting first.
    public func speakerBackfillReview() throws -> [SpeakerBackfillProposal] {
        try withChatDatabase { db in
            guard try Self.speakerTableExists(db: db) else { return [] }
            let meetings = try Self.voiceRows("""
                SELECT DISTINCT m.id, m.title, m.start_time, m.saved_recording_path, m.raw_transcript, m.source
                FROM \(Self.meetingSpeakersTable) s JOIN meetings m ON m.id = s.meeting_id
                WHERE s.channel = ? AND m.deleted_at IS NULL AND s.person_id IS NOT NULL
                  AND s.assigned_by IN ('backfill', 'suggested', 'confirmed')
                ORDER BY julianday(m.start_time), m.id
                """, [.text(Self.mixChannel)], db: db) {
                ($0.int(0), $0.text(1) ?? "", $0.text(2) ?? "", $0.text(3), $0.text(4) ?? "", $0.text(5) ?? "")
            }
            return try meetings.flatMap { meetingID, title, start, recording, transcript, source in
                let startDate = Self.backfillDate(start)
                let lines = startDate.map {
                    MeetingSpeakerAligner.timedLines(transcript: transcript,
                                                     timelineStart: Self.timelineStart(startTime: $0, source: source))
                } ?? []
                return try Self.currentSpeakerRows(meetingID: meetingID, db: db).compactMap { row -> SpeakerBackfillProposal? in
                    guard row.channel == Self.mixChannel, let personID = row.personID,
                          let assignment = row.assignment, [.backfill, .suggested, .confirmed].contains(assignment)
                    else { return nil }
                    return SpeakerBackfillProposal(
                        meetingID: meetingID, meetingTitle: title, meetingStart: Self.backfillDate(start),
                        speakerKey: row.speakerKey, label: row.label, personID: personID, personName: row.personName,
                        score: row.score, kind: Self.backfillKind(key: row.speakerKey, score: row.score),
                        isChecked: assignment == .backfill, isApplied: assignment == .confirmed,
                        speechSeconds: row.speechSeconds, recordingPath: recording,
                        sampleOffset: lines.filter { row.lineRefs.contains($0.ref) }
                            .max { $0.end - $0.offset < $1.end - $1.offset }?.offset
                    )
                }
            }
        }
    }

    /// Accepts a proposal (a backfill proposal or a live suggestion) through the confirm path:
    /// the speaker's lines show the person ("You" for you), the voice becomes the person's
    /// exemplar, and anyone but you joins the meeting's people. Throws `invalidName` when the
    /// person's name makes no label; name the speaker by hand then.
    public func acceptMeetingSpeakerProposal(meetingID: Int64, speakerKey: String, now: Date = Date()) throws {
        let label = try withChatDatabase { db -> String in
            guard let row = try Self.currentSpeakerRows(meetingID: meetingID, db: db).first(where: { $0.speakerKey == speakerKey }),
                  row.assignment == .backfill || row.assignment == .suggested, let personID = row.personID
            else { throw MeetingSpeakerNamingError.speakerNotFound }
            if personID == (try Self.selfPersonID(db: db)) { return Self.selfLabel }
            guard let label = row.personName.flatMap(MeetingSpeakerLabels.nameLabel(forDisplayName:))
            else { throw MeetingSpeakerNamingError.invalidName }
            return label
        }
        try confirmMeetingSpeaker(meetingID: meetingID, speakerKey: speakerKey, nameLabel: label, now: now)
    }

    /// Rejects a proposal: the person is not proposed for this speaker again.
    public func rejectSpeakerBackfillProposal(meetingID: Int64, speakerKey: String, now: Date = Date()) throws {
        try unnameMeetingSpeaker(meetingID: meetingID, speakerKey: speakerKey, now: now)
    }

    /// Undoes the meeting's accepted backfill names: their lines get their labels back, their
    /// voices leave the people's exemplars, and the proposals return to the review unchecked.
    public func undoSpeakerBackfill(meetingID: Int64, now: Date = Date()) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                for row in try Self.speakerRows(meetingID: meetingID, db: db)
                where row.channel == Self.mixChannel && row.assignment == .confirmed {
                    if row.label != row.speakerKey {
                        let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                        try relabel(ResolvedSpeaker(row), to: row.speakerKey, meetingID: meetingID, transcript: transcript, db: db)
                    }
                    try Self.upsertSpeaker(meetingID: meetingID, key: row.speakerKey, label: row.speakerKey, channel: row.channel,
                                           personID: row.personID, assignment: .suggested, score: row.score,
                                           lineRefs: row.lineRefs, now: now, db: db)
                    try Self.removeExemplar(meetingID: meetingID, speakerKey: row.speakerKey, db: db)
                }
            }
        }
    }

    // MARK: - Internals

    /// Speakers whose voice comes from the saved mono recording (mic and call averaged).
    static let mixChannel = "mix"
    /// The label of your own lines.
    static let selfLabel = "You"

    static func selfPersonID(db: OpaquePointer?) throws -> String? {
        guard try tableExists(speakerSelfTable, db: db),
              let stored = try voiceRows("SELECT person_id FROM \(speakerSelfTable) LIMIT 1", db: db, map: { $0.text(0) }).first ?? nil
        else { return nil }
        let resolved = try resolvedPersonID(stored, db: db)
        let exists = try !voiceRows("SELECT 1 FROM meeting_people WHERE id = ?", [.text(resolved)], db: db) { _ in true }.isEmpty
        return exists ? resolved : nil
    }

    private static func selfPersonSummary(_ personID: String, db: OpaquePointer?) throws -> SpeakerSelfPerson? {
        guard let name = try voiceRows("SELECT display_name FROM meeting_people WHERE id = ?", [.text(personID)], db: db, map: {
            $0.text(0)
        }).first ?? nil else { return nil }
        let count = try voiceRows("""
            SELECT COUNT(DISTINCT meeting_id) FROM meeting_participants
            WHERE person_id = ? AND source = 'calendar' AND is_suppressed = 0
            """, [.text(personID)], db: db) { Int($0.int(0)) }.first ?? 0
        return SpeakerSelfPerson(personID: personID, displayName: name, meetingCount: count)
    }

    /// The meeting's calendar people, merges resolved.
    static func calendarAttendees(meetingID: Int64, db: OpaquePointer?) throws -> Set<String> {
        Set(try voiceRows("""
            SELECT DISTINCT person_id FROM meeting_participants
            WHERE meeting_id = ? AND is_suppressed = 0 AND source = 'calendar' AND person_id IS NOT NULL
            """, [.integer(meetingID)], db: db) { $0.text(0) }.compactMap { $0 }.map { try resolvedPersonID($0, db: db) })
    }

    /// The people a voice of the meeting may be, with their exemplars: for a remote speaker,
    /// the calendar people when there are any (else everyone enrolled), never you; for your
    /// own side, you alone.
    static func voiceCandidates(
        meetingID: Int64, ownVoice: Bool, db: OpaquePointer?
    ) throws -> (people: [SpeakerVoiceprintMatcher.Person], field: SpeakerVoiceprintMatcher.Field) {
        let exemplars = try activeExemplarRows(db: db)
        let me = try selfPersonID(db: db)
        let byPerson = Dictionary(grouping: exemplars, by: \.personID)
        if ownVoice {
            guard let me, let mine = byPerson[me] else { return ([], .attendees) }
            return ([SpeakerVoiceprintMatcher.Person(personID: me, exemplars: mine.map(\.embedding))], .attendees)
        }
        let attendees = try calendarAttendees(meetingID: meetingID, db: db)
        let field: SpeakerVoiceprintMatcher.Field = attendees.subtracting([me].compactMap { $0 }).isEmpty ? .everyone : .attendees
        let people = byPerson
            .filter { $0.key != me && (field == .everyone || attendees.contains($0.key)) }
            .sorted { $0.key < $1.key }
            .map { SpeakerVoiceprintMatcher.Person(personID: $0.key, exemplars: $0.value.map(\.embedding)) }
        return (people, field)
    }

    static func speakerEmbedding(meetingID: Int64, speakerKey: String, db: OpaquePointer?) throws -> [Float]? {
        try voiceRows("""
            SELECT embedding FROM \(meetingSpeakersTable)
            WHERE meeting_id = ? AND speaker_key = ? AND embedder = ? AND embedding IS NOT NULL
            """, [.integer(meetingID), .text(speakerKey), .text(speakerEmbedder)], db: db) {
            $0.blob(0).flatMap(SpeakerVoiceVector.decode).flatMap(SpeakerVoiceVector.normalized)
        }.first ?? nil
    }

    /// (Re)computes the proposals of one backfilled meeting's open rows: unassigned ones and
    /// pending voice matches. Accepted, rejected and one-on-one proposals are kept.
    private static func proposeBackfill(meetingID: Int64, now: Date, db: OpaquePointer?) throws {
        let rows = try speakerRows(meetingID: meetingID, db: db).filter { $0.channel == mixChannel }
        let me = try selfPersonID(db: db)
        let transcript = try voiceRows("SELECT raw_transcript FROM meetings WHERE id = ?", [.integer(meetingID)], db: db) {
            $0.text(0) ?? ""
        }.first ?? ""
        let labels = MeetingSpeakerRewrite.speakerLines(in: transcript).map(\.label)
        let attendees = try calendarAttendees(meetingID: meetingID, db: db)
        let oneOnOne = me.flatMap { SpeakerBackfillPolicy.oneOnOnePerson(attendees: Array(attendees), selfPersonID: $0, labels: labels) }
        let remote = try voiceCandidates(meetingID: meetingID, ownVoice: false, db: db)
        let own = try voiceCandidates(meetingID: meetingID, ownVoice: true, db: db)

        for row in rows {
            let isOpen = row.assignment == nil
                || ((row.assignment == .backfill || row.assignment == .suggested) && row.score != nil)
            guard isOpen else { continue }
            let voice = try speakerEmbedding(meetingID: meetingID, speakerKey: row.speakerKey, db: db)
            var proposal: (personID: String, score: Float?, checked: Bool)?
            if MeetingSpeakerLabels.systemSpeakerNumber(row.speakerKey) != nil {
                if let oneOnOne {
                    proposal = (oneOnOne, nil, true)
                } else if let voice, let match = SpeakerBackfillPolicy.voiceProposal(centroid: voice, people: remote.people, field: remote.field) {
                    proposal = (match.personID, match.score, match.isChecked)
                }
            } else if MeetingSpeakerLabels.isDiarizedLabel(row.speakerKey) {
                if let voice, let match = SpeakerBackfillPolicy.voiceProposal(centroid: voice, people: own.people, field: own.field) {
                    proposal = (match.personID, match.score, match.isChecked)
                }
            } else if let me, voice != nil {
                proposal = (me, nil, true)
            }
            guard proposal != nil || row.assignment != nil else { continue }
            try upsertSpeaker(meetingID: meetingID, key: row.speakerKey, label: row.label, channel: row.channel,
                              personID: proposal?.personID, assignment: proposal.map { $0.checked ? .backfill : .suggested },
                              score: proposal?.score.map(Double.init), lineRefs: row.lineRefs, now: now, db: db)
        }
    }

    /// A live meeting's lines count from its start; an imported recording's from midnight.
    static func timelineStart(startTime: Date, source: String) -> Date {
        (MeetingSource(rawValue: source) ?? .meeting) == .meeting ? startTime : Calendar.current.startOfDay(for: startTime)
    }

    private static func backfillKind(key: String, score: Double?) -> SpeakerBackfillProposal.Kind {
        if MeetingSpeakerLabels.systemSpeakerNumber(key) != nil { return score == nil ? .oneOnOne : .voiceMatch }
        return MeetingSpeakerLabels.isDiarizedLabel(key) ? .ownVoiceInRoom : .ownVoice
    }

    static func backfillDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }
}
