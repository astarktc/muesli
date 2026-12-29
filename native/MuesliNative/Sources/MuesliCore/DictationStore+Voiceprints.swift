import Foundation
import SQLite3

/// One diarized voice of a meeting: a row of `muesli_meeting_speakers`, our own table (not
/// upstream's; created lazily by this file, never by `migrateIfNeeded`, with no foreign keys).
public struct MeetingSpeaker: Identifiable, Equatable, Sendable {
    /// How the row's person came to be. Only `manual` and `confirmed` count as Alex's word.
    public enum Assignment: String, Sendable {
        /// Named by hand.
        case manual
        /// Named automatically by a voice match, not yet confirmed.
        case auto
        /// An automatic or suggested match Alex confirmed.
        case confirmed
        /// A weaker voice match offered for confirmation; the transcript keeps the label.
        case suggested
        /// Proposed by the backfill of past meetings and checked for acceptance (a one-on-one,
        /// your own lines, or a strong match); the transcript keeps the label until accepted.
        case backfill
        /// A match Alex undid or rejected; `personID` is the person to not offer again.
        case rejected
    }

    public let meetingID: Int64
    /// The label at diarization time ("Speaker 2", "Local speaker 1"); never changes.
    public let speakerKey: String
    /// The label the transcript uses now: the key, or a name.
    public let label: String
    /// `system` (the call's audio) or `mic` (in-room microphone speakers).
    public let channel: String
    public let speechSeconds: Double
    /// The person, resolved through active People merges.
    public let personID: String?
    public let personName: String?
    public let assignment: Assignment?
    /// Cosine similarity of the voice match behind an `auto`, `suggested` or `confirmed` row.
    public let score: Double?
    /// This speaker's lines, so that two speakers given one name stay apart
    /// (`MeetingSpeakerRewrite.LineRef`).
    public let lineRefs: [MeetingSpeakerRewrite.LineRef]
    public let hasVoice: Bool
    /// Where in the meeting's saved recording the voice is heard alone; only with a voice, and
    /// only when the scan that heard it stored one (`MeetingSpeakerAligner.voiceSample`).
    public let sample: SpeakerVoiceSample?

    public var id: String { speakerKey }
    /// Times of this speaker's lines, each once, in transcript order.
    public var lineTimes: [String] {
        var seen = Set<String>()
        return lineRefs.map(\.timestamp).filter { seen.insert($0).inserted }
    }
    /// The transcript shows this row's person.
    public var isNamed: Bool { assignment == .manual || assignment == .auto || assignment == .confirmed }
    /// A person is offered for confirmation; the transcript keeps the label.
    public var isProposal: Bool { assignment == .suggested || assignment == .backfill }

    /// The speaker behind a line labelled `label`: the one row with that label that owns `line`.
    /// Without a line, the row only when no other row shares the label. Never a guess between
    /// speakers that share a name.
    public static func owner(
        ofLabel label: String, line: MeetingSpeakerRewrite.LineRef?, among speakers: [MeetingSpeaker]
    ) -> MeetingSpeaker? {
        let sharing = speakers.filter { $0.label == label }
        if let line { return sharing.first { $0.lineRefs.contains(line) } }
        return sharing.count == 1 ? sharing.first : nil
    }

    /// The rows as `transcript` has them now. Another writer (Edit Transcript, Send's Replace,
    /// a sync) may have replaced the transcript under them, and a row must never claim a line
    /// it does not carry:
    /// - a row keeps the lines that still carry its label;
    /// - a line whose text changed (so it no longer resolves) is found again at its timestamp
    ///   when it is the label's only lost line there and exactly one unclaimed line there
    ///   carries the label;
    /// - a row whose remaining lines all carry one other label follows them: that label, with
    ///   no person (the transcript no longer shows its name; its own key reads as unnamed);
    /// - any other row, with no line left or lines under several labels, is gone.
    public static func reconciled(_ rows: [MeetingSpeaker], transcript: String) -> [MeetingSpeaker] {
        let lines = MeetingSpeakerRewrite.prefixedLines(in: transcript)
        let labelOf = Dictionary(lines.map { ($0.ref, $0.label) }, uniquingKeysWith: { first, _ in first })
        let order = Dictionary(lines.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { first, _ in first })
        var kept = rows.map { row in row.lineRefs.filter { labelOf[$0] == row.label } }
        var claimed = Set(kept.joined())
        for label in Set(rows.map(\.label)) {
            var vanished: [String: [Int]] = [:]
            for index in rows.indices where rows[index].label == label {
                for ref in rows[index].lineRefs where labelOf[ref] == nil {
                    vanished[ref.timestamp, default: []].append(index)
                }
            }
            for (timestamp, owners) in vanished where owners.count == 1 {
                let free = lines.filter { $0.label == label && $0.ref.timestamp == timestamp && !claimed.contains($0.ref) }
                guard free.count == 1, let line = free.first else { continue }
                kept[owners[0]].append(line.ref)
                claimed.insert(line.ref)
            }
        }
        return rows.indices.compactMap { index in
            let row = rows[index]
            if !kept[index].isEmpty {
                let refs = kept[index].sorted { (order[$0] ?? 0) < (order[$1] ?? 0) }
                return refs == row.lineRefs ? row : row.with(label: row.label, lineRefs: refs, keepsPerson: true)
            }
            let remaining = row.lineRefs.filter { labelOf[$0] != nil }
            guard let label = remaining.first.flatMap({ labelOf[$0] }),
                  remaining.allSatisfy({ labelOf[$0] == label }) else { return nil }
            return row.with(label: label, lineRefs: remaining, keepsPerson: false)
        }
    }

    private func with(label: String, lineRefs: [MeetingSpeakerRewrite.LineRef], keepsPerson: Bool) -> MeetingSpeaker {
        MeetingSpeaker(
            meetingID: meetingID, speakerKey: speakerKey, label: label, channel: channel, speechSeconds: speechSeconds,
            personID: keepsPerson ? personID : nil, personName: keepsPerson ? personName : nil,
            assignment: keepsPerson ? assignment : nil, score: keepsPerson ? score : nil,
            lineRefs: lineRefs, hasVoice: hasVoice, sample: sample
        )
    }
}

/// Who a speaker is being named as.
public enum MeetingSpeakerPerson: Equatable, Sendable {
    case existing(personID: String)
    /// A new person, created through the People model's own participant path.
    case new(displayName: String)
}

public enum MeetingSpeakerNamingError: Error, LocalizedError, Equatable {
    case meetingBusy
    case invalidName
    case speakerNotFound
    case personNotFound
    case ambiguousSpeaker
    case transcriptChanged
    /// The speaker's proposed or matched person is no longer the one Alex was shown.
    case proposalChanged

    public var errorDescription: String? {
        switch self {
        case .meetingBusy: return "This meeting is still being recorded or processed. Name its speakers once it finishes."
        case .invalidName: return "Use a name of up to four words and 32 characters, without digits or colons."
        case .speakerNotFound: return "That speaker is no longer in the transcript."
        case .personNotFound: return "That person no longer exists."
        case .ambiguousSpeaker: return "Several speakers share this name. Use the Speakers list, or right-click one of their lines."
        case .transcriptChanged: return "The transcript changed since this speaker's lines were recorded. Nothing was renamed."
        case .proposalChanged: return "This speaker's person changed since it was shown. Nothing was changed; look again."
        }
    }
}

/// Speaker names (our voiceprints patch). Naming rewrites the label of the speaker's
/// transcript lines in `meetings.raw_transcript` and records the speaker → person link in
/// `muesli_meeting_speakers`. Person ids are `meeting_people.id` as written; reads resolve
/// them through active `meeting_people_merges`, so a merge and its undo need no rewrite here.
extension DictationStore {
    static let meetingSpeakersTable = "muesli_meeting_speakers"
    /// Each person's exemplar voices. Biometric data: local to this Mac, never sent (Send's
    /// bundle carries neither table) and swept when its person is gone.
    static let voiceprintsTable = "muesli_voiceprints"
    /// The WeSpeaker v2 model FluidAudio's `DiarizerManager` embeds speakers with (256-d).
    public static let speakerEmbedder = "fluidaudio/speaker-diarization-coreml/wespeaker_v2"

    // MARK: - Reads

    /// The meeting's speakers in key order, as its transcript has them now
    /// (`MeetingSpeaker.reconciled`); empty when the table does not exist yet.
    public func meetingSpeakers(meetingID: Int64) throws -> [MeetingSpeaker] {
        try withChatDatabase { db in try Self.currentSpeakerRows(meetingID: meetingID, db: db) }
    }

    /// The labels upstream's summary must not rename: a speaker named by hand or by voice keeps
    /// that name, one whose automatic name Alex turned down is not named automatically again
    /// (upstream closes a label the same way when its own name is reverted), and any other name
    /// stays unless the summary gave it, as in a meeting sent from the Mac it was named on. A
    /// name in several segments of a resumed meeting stays too: the summary's record says it gave
    /// the name, not in which segment.
    public func speakerLabelsClosedToSummary(meetingID: Int64) throws -> Set<String> {
        let transcript = try meetingRawTranscript(id: meetingID) ?? ""
        let segments = transcript.components(separatedBy: "\n— Resumed —\n").map { Set(SpeakerTranscriptRewriter.extractSpeakerLabels(from: $0)) }
        let summaryNames = Set(try listMeetingSpeakerAttributions(meetingID: meetingID).filter { $0.source != .manual }.map(\.displayName))
        let names = segments.reduce(into: Set<String>()) { $0.formUnion($1) }.filter { name in
            !MeetingSpeakerLabels.isBuiltInLabel(name)
                && (!summaryNames.contains(name) || segments.filter { $0.contains(name) }.count > 1)
        }
        return Set(try meetingSpeakers(meetingID: meetingID).filter { $0.isNamed || $0.assignment == .rejected }.map(\.label)).union(names)
    }

    /// The meeting's people (not removed), one entry per person, for the naming picker.
    public func meetingSpeakerPeople(meetingID: Int64) throws -> [MeetingParticipantDraft] {
        try withChatDatabase { db in
            let rows = try Self.voiceRows("""
                SELECT p.person_id, COALESCE(person.display_name, p.display_name), p.email_address
                FROM meeting_participants p LEFT JOIN meeting_people person ON person.id = p.person_id
                WHERE p.meeting_id = ? AND p.is_suppressed = 0 AND p.person_id IS NOT NULL
                ORDER BY p.insertion_order, p.participant_identifier
                """, [.integer(meetingID)], db: db) { ($0.text(0) ?? "", $0.text(1) ?? "", $0.text(2)) }
            var seen = Set<String>()
            return rows.compactMap { id, name, email in
                guard !id.isEmpty, seen.insert(id).inserted else { return nil }
                return MeetingParticipantDraft(participantIdentifier: id, displayName: name, emailAddress: email, personID: id)
            }
        }
    }

    // MARK: - Naming

    /// Adds the person as a manual participant of the meeting through upstream's participant
    /// path (`attachMeetingParticipant` → `upsertMeetingParticipants`) unless they already
    /// attend, creating a new person first when asked. Returns the person id.
    public func addMeetingSpeakerPerson(meetingID: Int64, _ person: MeetingSpeakerPerson) throws -> String {
        switch person {
        case .new(let displayName):
            let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw MeetingSpeakerNamingError.invalidName }
            let identifier = "manual:\(UUID().uuidString)"
            try attachMeetingParticipant(
                meetingID: meetingID,
                participant: MeetingParticipantDraft(participantIdentifier: identifier, displayName: name)
            )
            let created = try withChatDatabase { db in
                try Self.voiceRows(
                    "SELECT person_id FROM meeting_participants WHERE meeting_id = ? AND participant_identifier = ?",
                    [.integer(meetingID), .text(identifier)], db: db
                ) { $0.text(0) }.first ?? nil
            }
            guard let created else { throw MeetingSpeakerNamingError.personNotFound }
            return created
        case .existing(let requested):
            let (personID, name, attends) = try withChatDatabase { db -> (String, String?, Bool) in
                let personID = try Self.resolvedPersonID(requested, db: db)
                let name = try Self.voiceRows("SELECT display_name FROM meeting_people WHERE id = ?",
                                              [.text(personID)], db: db) { $0.text(0) }.first ?? nil
                let attends = try !Self.voiceRows("""
                    SELECT 1 FROM meeting_participants WHERE meeting_id = ? AND person_id = ? AND is_suppressed = 0 LIMIT 1
                    """, [.integer(meetingID), .text(personID)], db: db) { _ in true }.isEmpty
                return (personID, name, attends)
            }
            guard let name else { throw MeetingSpeakerNamingError.personNotFound }
            if !attends {
                try attachMeetingParticipant(
                    meetingID: meetingID,
                    participant: MeetingParticipantDraft(participantIdentifier: personID, displayName: name, personID: personID)
                )
            }
            return personID
        }
    }

    /// Names the speaker whose lines carry `label` (the one that owns `line`, when several
    /// speakers share it) as `personID`, shown as `nameLabel`: one transaction rewrites the
    /// speaker's line prefixes in the transcript and records the link as a manual assignment.
    public func nameMeetingSpeaker(
        meetingID: Int64,
        label: String,
        at line: MeetingSpeakerRewrite.LineRef? = nil,
        personID: String,
        nameLabel: String,
        now: Date = Date()
    ) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.createSpeakerTables(db: db)
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                guard try !Self.voiceRows("SELECT 1 FROM meeting_people WHERE id = ?", [.text(personID)], db: db) { _ in true }.isEmpty
                else { throw MeetingSpeakerNamingError.personNotFound }
                // A name, or "You" for you ("This is me").
                guard try Self.isAcceptableLabel(nameLabel, for: personID, db: db) else { throw MeetingSpeakerNamingError.invalidName }
                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                let speaker = try Self.speakerForLabel(label, at: line, meetingID: meetingID, transcript: transcript, db: db)
                try relabel(speaker, to: nameLabel, meetingID: meetingID, transcript: transcript, db: db)
                try Self.upsertSpeaker(
                    meetingID: meetingID, key: speaker.key, label: nameLabel, channel: speaker.channel,
                    personID: personID, assignment: .manual, score: nil, lineRefs: speaker.lineRefs, now: now, db: db
                )
                try Self.storeExemplar(meetingID: meetingID, speakerKey: speaker.key, personID: personID,
                                       isManual: true, now: now, db: db)
            }
        }
    }

    /// Gives the speaker its diarization label back. An automatic or suggested match becomes
    /// `rejected`, so it is not offered again; a manual or confirmed name is simply removed.
    /// With `expectedPersonID` (the person Alex was shown), throws `proposalChanged` when the
    /// speaker's person is now someone else, so that person is never rejected unseen.
    public func unnameMeetingSpeaker(
        meetingID: Int64, speakerKey: String, expecting expectedPersonID: String? = nil, now: Date = Date()
    ) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                guard try Self.speakerTableExists(db: db),
                      let row = try Self.speakerRows(meetingID: meetingID, db: db).first(where: { $0.speakerKey == speakerKey })
                else { throw MeetingSpeakerNamingError.speakerNotFound }
                if let expectedPersonID, row.personID != expectedPersonID { throw MeetingSpeakerNamingError.proposalChanged }
                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                try relabel(ResolvedSpeaker(row), to: row.speakerKey, meetingID: meetingID, transcript: transcript, db: db)
                let wasMatch = row.assignment == .auto || row.assignment == .suggested || row.assignment == .backfill
                try Self.upsertSpeaker(
                    meetingID: meetingID, key: row.speakerKey, label: row.speakerKey, channel: row.channel,
                    personID: wasMatch ? row.personID : nil, assignment: wasMatch ? .rejected : nil,
                    score: wasMatch ? row.score : nil, lineRefs: row.lineRefs, now: now, db: db
                )
                try Self.removeExemplar(meetingID: meetingID, speakerKey: row.speakerKey, db: db)
            }
        }
    }

    /// Refuses upstream's rename and revert, which rewrite every line with `label`, while one of
    /// our named speakers carries it: that speaker would lose a name given by hand or by voice.
    public func requireNoNamedSpeaker(labelled label: String, meetingID: Int64) throws {
        guard try !meetingSpeakers(meetingID: meetingID).contains(where: { $0.isNamed && $0.label == label })
        else { throw MeetingSpeakerNamingError.ambiguousSpeaker }
    }

    /// "Not <name>" for a name upstream's summary gave: this speaker's own lines get its
    /// diarization label back, whoever else carries the name, and it is not named automatically
    /// again. Upstream's own revert goes by name and would rewrite every speaker who has it.
    public func revertSummaryName(meetingID: Int64, speakerKey: String, expecting label: String, now: Date = Date()) throws {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                guard try Self.speakerTableExists(db: db),
                      let row = try Self.speakerRows(meetingID: meetingID, db: db).first(where: { $0.speakerKey == speakerKey })
                else { throw MeetingSpeakerNamingError.speakerNotFound }
                guard row.label == label, !row.isNamed else { throw MeetingSpeakerNamingError.proposalChanged }
                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                // Upstream keys its row by the label it replaced, after a prefix in a resumed meeting.
                try Self.voiceExecute("""
                    DELETE FROM meeting_speaker_attributions
                    WHERE meeting_id = ? AND display_name = ? AND source != ? AND (speaker_key = ? OR speaker_key LIKE '%:' || ?)
                    """, [.integer(meetingID), .text(label), .text(SpeakerAttributionSource.manual.rawValue),
                          .text(speakerKey), .text(speakerKey)], db: db)
                try relabel(ResolvedSpeaker(row), to: speakerKey, meetingID: meetingID, transcript: transcript, db: db)
                try Self.upsertSpeaker(
                    meetingID: meetingID, key: speakerKey, label: speakerKey, channel: row.channel, personID: nil,
                    assignment: .rejected, score: nil, lineRefs: row.lineRefs, now: now, db: db
                )
            }
        }
    }

    // MARK: - Voices

    /// Records a finished recording's diarized speakers (one channel) and returns the transcript
    /// to save. A resumed meeting's new speakers are numbered on from the ones it already has on
    /// their channel ("Speaker 3" rather than a second "Speaker 1", "Local speaker 3" rather
    /// than a second "Local speaker 1"), in the transcript and in the rows alike, so an earlier
    /// session's speakers keep their rows, names and voices. Only speakers with lines in the
    /// transcript get a row.
    ///
    /// Each voice is then matched against the enrolled people: the meeting's calendar people
    /// when it has any, else everyone (`SpeakerVoiceprintMatcher`). A confident match names the
    /// speaker in the transcript as `auto`; a weaker one is stored as `suggested` and changes
    /// nothing. Neither becomes an exemplar until Alex confirms it.
    public func recordMeetingSpeakers(
        meetingID: Int64,
        transcript: String,
        channel: String = "system",
        observations: [MeetingSpeakerObservation],
        now: Date = Date()
    ) throws -> String {
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.createSpeakerTables(db: db)
                let stored = try Self.voiceRows("SELECT raw_transcript FROM meetings WHERE id = ?",
                                                [.integer(meetingID)], db: db) { $0.text(0) ?? "" }.first ?? ""
                let existing = try Self.speakerRows(meetingID: meetingID, db: db)
                var transcript = transcript
                var observations = observations
                if let series = MeetingSpeakerLabels.DiarizedSeries(channel: channel) {
                    let offset = (existing.map(\.speakerKey) + MeetingSpeakerRewrite.speakerLines(in: stored).map(\.label))
                        .compactMap(series.number).max() ?? 0
                    if offset > 0 { (transcript, observations) = Self.renumbered(transcript, observations, in: series, by: offset) }
                }
                var recorded: [(MeetingSpeakerObservation, [MeetingSpeakerRewrite.LineRef])] = []
                for observation in observations {
                    let lineRefs = MeetingSpeakerRewrite.lines(of: observation.key, in: transcript)
                    guard !lineRefs.isEmpty else { continue }
                    try Self.insertObservedSpeaker(
                        observation, meetingID: meetingID, channel: channel, lineRefs: lineRefs, now: now, db: db
                    )
                    recorded.append((observation, lineRefs))
                }
                return try recognize(recorded, meetingID: meetingID, channel: channel, transcript: transcript, now: now, db: db)
            }
        }
    }

    /// Confirms an automatic, suggested or backfill match: the speaker keeps (or, for a
    /// proposal, takes) the person's name as `nameLabel` ("You" for you), its voice becomes an
    /// exemplar of the person, and anyone but you joins the meeting's people unless they
    /// attend, as naming by hand does (`addMeetingSpeakerPerson`). Every confirmation goes
    /// through here: the bubble and the Speakers list, a suggestion's accept, the backfill's
    /// accept and a re-transcription's re-applied name. With `expectedPersonID` (the person
    /// Alex was shown), throws `proposalChanged` when the match is now someone else.
    public func confirmMeetingSpeaker(
        meetingID: Int64, speakerKey: String, nameLabel: String, expecting expectedPersonID: String? = nil,
        now: Date = Date()
    ) throws {
        // Checked first, so a confirmation that would fail adds nobody to the meeting.
        let attendee = try withChatDatabase { db -> String? in
            guard let row = try Self.currentSpeakerRows(meetingID: meetingID, db: db).first(where: { $0.speakerKey == speakerKey }),
                  [.auto, .suggested, .backfill].contains(row.assignment), let personID = row.personID
            else { throw MeetingSpeakerNamingError.speakerNotFound }
            if let expectedPersonID, personID != expectedPersonID { throw MeetingSpeakerNamingError.proposalChanged }
            guard try Self.isAcceptableLabel(nameLabel, for: personID, db: db) else { throw MeetingSpeakerNamingError.invalidName }
            _ = try Self.editableTranscript(meetingID: meetingID, db: db)
            return personID == (try Self.selfPersonID(db: db)) ? nil : personID
        }
        if let attendee {
            _ = try addMeetingSpeakerPerson(meetingID: meetingID, .existing(personID: attendee))
        }
        try withChatDatabase { db in
            try Self.voiceTransaction(db: db) {
                try Self.reconcileSpeakerRows(meetingID: meetingID, db: db)
                guard try Self.speakerTableExists(db: db),
                      let row = try Self.speakerRows(meetingID: meetingID, db: db).first(where: { $0.speakerKey == speakerKey }),
                      [.auto, .suggested, .backfill].contains(row.assignment), let personID = row.personID
                else { throw MeetingSpeakerNamingError.speakerNotFound }
                if let expectedPersonID, personID != expectedPersonID { throw MeetingSpeakerNamingError.proposalChanged }
                guard try Self.isAcceptableLabel(nameLabel, for: personID, db: db) else { throw MeetingSpeakerNamingError.invalidName }
                let transcript = try Self.editableTranscript(meetingID: meetingID, db: db)
                if row.label != nameLabel {
                    try relabel(ResolvedSpeaker(row), to: nameLabel, meetingID: meetingID, transcript: transcript, db: db)
                }
                try Self.upsertSpeaker(
                    meetingID: meetingID, key: row.speakerKey, label: nameLabel, channel: row.channel, personID: personID,
                    assignment: .confirmed, score: row.score, lineRefs: row.lineRefs, now: now, db: db
                )
                try Self.storeExemplar(meetingID: meetingID, speakerKey: row.speakerKey, personID: personID,
                                       isManual: false, now: now, db: db)
            }
        }
    }

    /// Deletes a meeting's speaker rows, as after a re-transcription replaced its labels. The
    /// people's exemplars stay.
    public func deleteMeetingSpeakers(meetingID: Int64) throws {
        try withChatDatabase { db in
            guard try Self.speakerTableExists(db: db) else { return }
            try Self.voiceExecute("DELETE FROM \(Self.meetingSpeakersTable) WHERE meeting_id = ?", [.integer(meetingID)], db: db)
        }
    }

    /// How many exemplar voices the person (merges resolved) is recognized by: at most
    /// `VoiceprintExemplars.maximumPerPerson`, merged people included (`activeExemplarRows`).
    public func voiceprintCount(personID: String) throws -> Int {
        try withChatDatabase { db in
            guard try Self.tableExists(Self.voiceprintsTable, db: db) else { return 0 }
            let person = try Self.resolvedPersonID(personID, db: db)
            return try Self.activeExemplarRows(db: db).filter { $0.personID == person }.count
        }
    }

    /// How many exemplar voices "Forget voice" deletes for the person: every one stored for
    /// them, merged people's included, past the cap they are matched by.
    public func storedVoiceprintCount(personID: String) throws -> Int {
        try withChatDatabase { db in try Self.storedVoiceprintIDs(personID: personID, db: db).count }
    }

    /// "Forget voice": deletes every exemplar of the person (merges resolved). Their names in
    /// transcripts and the meetings' speaker rows stay.
    @discardableResult
    public func forgetVoice(personID: String) throws -> Int {
        try withChatDatabase { db in
            guard try Self.tableExists(Self.voiceprintsTable, db: db) else { return 0 }
            return try Self.voiceTransaction(db: db) {
                let ids = try Self.storedVoiceprintIDs(personID: personID, db: db)
                for id in ids {
                    try Self.voiceExecute("DELETE FROM \(Self.voiceprintsTable) WHERE id = ?", [.integer(id)], db: db)
                }
                return ids.count
            }
        }
    }

    /// Deletes the voices of a person People is deleting, merged-in people's included: their own
    /// rows outlive the deletion, so left behind, those voices would still be recognized.
    static func deleteVoices(ofPersonBeingDeleted personID: String, db: OpaquePointer?) throws {
        guard try tableExists(voiceprintsTable, db: db) else { return }
        for (id, stored) in try voiceRows("SELECT id, person_id FROM \(voiceprintsTable)", db: db, map: { ($0.int(0), $0.text(1) ?? "") }) {
            guard try stored == personID || resolvedPersonID(stored, db: db) == personID else { continue }
            try voiceExecute("DELETE FROM \(voiceprintsTable) WHERE id = ?", [.integer(id)], db: db)
        }
    }

    /// Every exemplar stored for the person, merges resolved, whatever its embedder: what
    /// "Forget voice" deletes and its dialog counts.
    private static func storedVoiceprintIDs(personID: String, db: OpaquePointer?) throws -> [Int64] {
        guard try tableExists(voiceprintsTable, db: db) else { return [] }
        let person = try resolvedPersonID(personID, db: db)
        let rows = try voiceRows("SELECT id, person_id FROM \(voiceprintsTable) ORDER BY id", db: db) { ($0.int(0), $0.text(1) ?? "") }
        var resolved: [String: String] = [:]
        return try rows.compactMap { id, stored in
            if resolved[stored] == nil { resolved[stored] = try resolvedPersonID(stored, db: db) }
            return resolved[stored] == person ? id : nil
        }
    }

    /// The purge sweep, run at launch and after meetings are deleted or cleared: speaker rows
    /// whose meeting is deleted or gone, and exemplars whose person is gone. Neither table has
    /// a foreign key, so this keeps the biometric rows from outliving their meetings and people.
    @discardableResult
    public func purgeOrphanedVoiceData() throws -> (speakers: Int, voiceprints: Int) {
        try withChatDatabase { db in
            var removed = (speakers: 0, voiceprints: 0)
            if try Self.speakerTableExists(db: db) {
                try Self.voiceExecute("""
                    DELETE FROM \(Self.meetingSpeakersTable)
                    WHERE meeting_id NOT IN (SELECT id FROM meetings WHERE deleted_at IS NULL)
                    """, db: db)
                removed.speakers = Int(sqlite3_changes(db))
            }
            for table in [Self.scanFailuresTable, Self.sampleRescansTable] {
                guard try Self.tableExists(table, db: db) else { continue }
                try Self.voiceExecute("""
                    DELETE FROM \(table)
                    WHERE meeting_id NOT IN (SELECT id FROM meetings WHERE deleted_at IS NULL)
                    """, db: db)
            }
            if try Self.tableExists(Self.voiceprintsTable, db: db) {
                try Self.voiceExecute(
                    "DELETE FROM \(Self.voiceprintsTable) WHERE person_id NOT IN (SELECT id FROM meeting_people)", db: db
                )
                removed.voiceprints = Int(sqlite3_changes(db))
            }
            return removed
        }
    }

    // MARK: - Recognition

    /// Matches each recorded voice and applies the decisions to the rows and the transcript.
    /// `candidates` replaces the usual people (`voiceCandidates`) when given.
    func recognize(
        _ recorded: [(MeetingSpeakerObservation, [MeetingSpeakerRewrite.LineRef])], meetingID: Int64, channel: String,
        transcript: String, now: Date, db: OpaquePointer?,
        candidates: (people: [SpeakerVoiceprintMatcher.Person], field: SpeakerVoiceprintMatcher.Field)? = nil
    ) throws -> String {
        // The call's speakers may be anyone but you; the room's microphone speakers are
        // matched against your voice only, which shows as "You".
        let isOwnSide = channel == "mic"
        let (people, field) = try candidates ?? Self.voiceCandidates(meetingID: meetingID, ownVoice: isOwnSide, db: db)
        guard !people.isEmpty else { return transcript }
        var transcript = transcript
        for (observation, lineRefs) in recorded {
            guard let centroid = observation.centroid.flatMap(SpeakerVoiceVector.normalized),
                  observation.speechSeconds >= VoiceprintExemplars.minimumSpeechSeconds,
                  let decision = SpeakerVoiceprintMatcher.decide(centroid: centroid, people: people, field: field)
            else { continue }
            switch decision {
            case .auto(let personID, let score):
                let name = try Self.voiceRows("SELECT display_name FROM meeting_people WHERE id = ?", [.text(personID)], db: db) {
                    $0.text(0)
                }.first ?? nil
                if let label = isOwnSide ? Self.selfLabel : name.flatMap(MeetingSpeakerLabels.nameLabel(forDisplayName:)) {
                    transcript = MeetingSpeakerRewrite.rewrite(
                        transcript, lines: Set(lineRefs), label: observation.key, to: label
                    ).transcript
                    try Self.upsertSpeaker(meetingID: meetingID, key: observation.key, label: label, channel: channel,
                                           personID: personID, assignment: .auto, score: Double(score),
                                           lineRefs: lineRefs, now: now, db: db)
                } else {
                    // No usable label for the name: offer it instead.
                    try Self.upsertSpeaker(meetingID: meetingID, key: observation.key, label: observation.key, channel: channel,
                                           personID: personID, assignment: .suggested, score: Double(score),
                                           lineRefs: lineRefs, now: now, db: db)
                }
            case .suggestion(let personID, let score):
                try Self.upsertSpeaker(meetingID: meetingID, key: observation.key, label: observation.key, channel: channel,
                                       personID: personID, assignment: .suggested, score: Double(score),
                                       lineRefs: lineRefs, now: now, db: db)
            }
        }
        return transcript
    }

    // MARK: - Exemplars

    struct ExemplarRow {
        let id: Int64
        /// Resolved through active merges.
        let personID: String
        /// As written: the person the exemplar was admitted for.
        let storedPersonID: String
        let embedding: [Float]
        let isManual: Bool
        let createdAt: Double

        var exemplar: VoiceprintExemplars.Exemplar {
            .init(id: id, embedding: embedding, isManual: isManual, createdAt: createdAt)
        }
    }

    /// The exemplars each person (merges resolved) is matched by. Admission keeps each person
    /// as written at the cap, so only a People merge can give one person more: then the cap is
    /// applied over the merged person by the admission rule (`VoiceprintExemplars.selection`),
    /// without deleting anything, so undoing the merge gives each side its own voices back.
    static func activeExemplarRows(db: OpaquePointer?) throws -> [ExemplarRow] {
        let rows = try exemplarRows(db: db)
        return Dictionary(grouping: rows, by: \.personID).values.flatMap { personRows -> [ExemplarRow] in
            guard personRows.count > VoiceprintExemplars.maximumPerPerson else { return personRows }
            let kept = Set(VoiceprintExemplars.selection(personRows.map(\.exemplar)).compactMap(\.id))
            return personRows.filter { kept.contains($0.id) }
        }.sorted { $0.id < $1.id }
    }

    /// Every usable exemplar of the current embedder, merged people included.
    static func exemplarRows(db: OpaquePointer?) throws -> [ExemplarRow] {
        guard try tableExists(voiceprintsTable, db: db) else { return [] }
        let rows = try voiceRows("""
            SELECT id, person_id, embedding, origin, created_at FROM \(voiceprintsTable) WHERE embedder = ? ORDER BY id
            """, [.text(speakerEmbedder)], db: db) { row in
            (row.int(0), row.text(1) ?? "", row.blob(2), row.text(3), row.double(4))
        }
        var resolved: [String: String] = [:]
        return try rows.compactMap { id, person, blob, origin, createdAt in
            guard let embedding = blob.flatMap(SpeakerVoiceVector.decode), SpeakerVoiceVector.isUsable(embedding) else { return nil }
            if resolved[person] == nil { resolved[person] = try resolvedPersonID(person, db: db) }
            return ExemplarRow(id: id, personID: resolved[person] ?? person, storedPersonID: person, embedding: embedding,
                               isManual: origin == MeetingSpeaker.Assignment.manual.rawValue, createdAt: createdAt)
        }
    }

    /// Stores the speaker's voice as an exemplar of `personID`, replacing an earlier exemplar
    /// from the same speaker. Callers pass only confirmed assignments (named by hand, or a
    /// match Alex confirmed), so an unconfirmed automatic match never becomes a voice. A
    /// speaker without a voice (under the minimum speech, or another embedder) adds nothing.
    static func storeExemplar(
        meetingID: Int64, speakerKey: String, personID: String, isManual: Bool, now: Date, db: OpaquePointer?
    ) throws {
        try removeExemplar(meetingID: meetingID, speakerKey: speakerKey, db: db)
        guard let voice = try voiceRows("""
            SELECT embedding, speech_seconds, channel FROM \(meetingSpeakersTable)
            WHERE meeting_id = ? AND speaker_key = ? AND embedder = ? AND embedding IS NOT NULL
            """, [.integer(meetingID), .text(speakerKey), .text(speakerEmbedder)], db: db, map: {
                ($0.blob(0).flatMap(SpeakerVoiceVector.decode), $0.double(1), $0.text(2) ?? "system")
            }).first,
            let embedding = voice.0.flatMap(SpeakerVoiceVector.normalized),
            voice.1 >= VoiceprintExemplars.minimumSpeechSeconds else { return }
        let person = try resolvedPersonID(personID, db: db)
        // Admitted among the exemplars written for this person only: the cap holds per person
        // as written, and a merged-in person's voices are never deleted for a newcomer, so the
        // merge stays undoable. Over the merged person the cap holds at read
        // (`activeExemplarRows`).
        let existing = try exemplarRows(db: db).filter { $0.storedPersonID == person && $0.embedding.count == embedding.count }
        let admission = VoiceprintExemplars.admit(
            .init(id: nil, embedding: embedding, isManual: isManual, createdAt: now.timeIntervalSince1970),
            into: existing.map(\.exemplar)
        )
        switch admission {
        case .reject:
            return
        case .addReplacing(let id):
            try voiceExecute("DELETE FROM \(voiceprintsTable) WHERE id = ?", [.integer(id)], db: db)
        case .add:
            break
        }
        try voiceExecute("""
            INSERT INTO \(voiceprintsTable)
                (person_id, embedder, dimension, embedding, channel, speech_seconds, origin, source_meeting_id, source_key, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(person), .text(speakerEmbedder), .integer(Int64(embedding.count)),
                  .blob(SpeakerVoiceVector.encode(embedding)), .text(voice.2), .real(voice.1),
                  .text(isManual ? MeetingSpeaker.Assignment.manual.rawValue : MeetingSpeaker.Assignment.confirmed.rawValue),
                  .integer(meetingID), .text(speakerKey), .real(now.timeIntervalSince1970)], db: db)
    }

    static func removeExemplar(meetingID: Int64, speakerKey: String, db: OpaquePointer?) throws {
        guard try tableExists(voiceprintsTable, db: db) else { return }
        try voiceExecute("DELETE FROM \(voiceprintsTable) WHERE source_meeting_id = ? AND source_key = ?",
                         [.integer(meetingID), .text(speakerKey)], db: db)
    }

    /// Adds a new speaker row. A row with the key already there is an error, never replaced:
    /// it would take another speaker's name, voice and lines (callers number new speakers
    /// apart from the meeting's rows first).
    static func insertObservedSpeaker(
        _ observation: MeetingSpeakerObservation, meetingID: Int64, channel: String,
        lineRefs: [MeetingSpeakerRewrite.LineRef], now: Date, db: OpaquePointer?
    ) throws {
        let centroid = observation.speechSeconds >= VoiceprintExemplars.minimumSpeechSeconds
            ? observation.centroid.flatMap(SpeakerVoiceVector.normalized) : nil
        // A sample plays the voice; without one kept there is nothing to hear.
        let sample = centroid == nil ? nil : observation.sample
        try voiceExecute("""
            INSERT INTO \(meetingSpeakersTable)
                (meeting_id, speaker_key, label, channel, embedding, speech_seconds, embedder, line_refs, updated_at,
                 sample_start, sample_seconds)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.integer(meetingID), .text(observation.key), .text(observation.key), .text(channel),
                  centroid.map { .blob(SpeakerVoiceVector.encode($0)) } ?? .null, .real(observation.speechSeconds),
                  .text(speakerEmbedder), .text(try encodedLineRefs(lineRefs)), .real(now.timeIntervalSince1970),
                  sample.map { .real($0.start) } ?? .null, sample.map { .real($0.seconds) } ?? .null], db: db)
    }

    /// Stores where a row's voice can be heard (`SpeakerVoiceSample`).
    static func storeVoiceSample(
        _ sample: SpeakerVoiceSample?, meetingID: Int64, speakerKey: String, db: OpaquePointer?
    ) throws {
        try voiceExecute("""
            UPDATE \(meetingSpeakersTable) SET sample_start = ?, sample_seconds = ? WHERE meeting_id = ? AND speaker_key = ?
            """, [sample.map { .real($0.start) } ?? .null, sample.map { .real($0.seconds) } ?? .null,
                  .integer(meetingID), .text(speakerKey)], db: db)
    }

    static func encodedLineRefs(_ lineRefs: [MeetingSpeakerRewrite.LineRef]) throws -> String {
        String(decoding: try JSONEncoder().encode(lineRefs), as: UTF8.self)
    }

    /// "Speaker N" (or "Local speaker N") becomes N+offset in the transcript's line prefixes and
    /// the keys, highest first so no renamed label collides with one still to be renamed.
    private static func renumbered(
        _ transcript: String, _ observations: [MeetingSpeakerObservation],
        in series: MeetingSpeakerLabels.DiarizedSeries, by offset: Int
    ) -> (String, [MeetingSpeakerObservation]) {
        var transcript = transcript
        let numbers = observations.compactMap { series.number($0.key) }.sorted(by: >)
        for number in numbers {
            transcript = MeetingSpeakerRewrite.rewrite(transcript, label: series.label(number), to: series.label(number + offset))
        }
        let renamed = observations.map { observation in
            series.number(observation.key).map {
                MeetingSpeakerObservation(key: series.label($0 + offset), centroid: observation.centroid,
                                          speechSeconds: observation.speechSeconds, sample: observation.sample)
            } ?? observation
        }
        return (transcript, renamed)
    }

    // MARK: - Internals

    struct ResolvedSpeaker {
        var key: String
        var label: String
        var channel: String
        var lineRefs: [MeetingSpeakerRewrite.LineRef]

        init(key: String, label: String, channel: String, lineRefs: [MeetingSpeakerRewrite.LineRef]) {
            self.key = key
            self.label = label
            self.channel = channel
            self.lineRefs = lineRefs
        }

        init(_ row: MeetingSpeaker) {
            self.init(key: row.speakerKey, label: row.label, channel: row.channel, lineRefs: row.lineRefs)
        }
    }

    /// The speaker whose lines carry `label`: the row that owns `line` (`MeetingSpeaker.owner`),
    /// or a new speaker for a diarized label no row carries. A line no longer in the transcript
    /// with that label means the caller looked at another transcript than this one.
    private static func speakerForLabel(
        _ label: String, at line: MeetingSpeakerRewrite.LineRef?, meetingID: Int64, transcript: String,
        db: OpaquePointer?
    ) throws -> ResolvedSpeaker {
        if let line, MeetingSpeakerRewrite.labels(in: transcript)[line] != label {
            throw MeetingSpeakerNamingError.transcriptChanged
        }
        let rows = try speakerRows(meetingID: meetingID, db: db)
        if let row = MeetingSpeaker.owner(ofLabel: label, line: line, among: rows) { return ResolvedSpeaker(row) }
        if rows.contains(where: { $0.label == label }) {
            throw line == nil ? MeetingSpeakerNamingError.ambiguousSpeaker : MeetingSpeakerNamingError.speakerNotFound
        }
        let lineRefs = MeetingSpeakerRewrite.lines(of: label, in: transcript)
        guard MeetingSpeakerLabels.isDiarizedLabel(label), !lineRefs.isEmpty
        else { throw MeetingSpeakerNamingError.speakerNotFound }
        let channel = rows.first(where: { $0.speakerKey == label })?.channel
            ?? (label.lowercased().hasPrefix("local speaker") ? "mic" : "system")
        return ResolvedSpeaker(key: label, label: label, channel: channel, lineRefs: lineRefs)
    }

    /// Rewrites the speaker's own lines (`lineRefs`) from its current label to `newLabel` and
    /// writes the transcript back; no other line changes, whoever else shares the label. Every
    /// one of those lines must still carry the label, and no other speaker may claim one of
    /// them; otherwise nothing is written.
    func relabel(
        _ speaker: ResolvedSpeaker, to newLabel: String, meetingID: Int64, transcript: String, db: OpaquePointer?
    ) throws {
        let lines = Set(speaker.lineRefs)
        let claimed = try Self.speakerRows(meetingID: meetingID, db: db)
            .filter { $0.speakerKey != speaker.key && $0.label == speaker.label }
            .contains { !lines.isDisjoint(with: $0.lineRefs) }
        if claimed { throw MeetingSpeakerNamingError.ambiguousSpeaker }
        let result = MeetingSpeakerRewrite.rewrite(transcript, lines: lines, label: speaker.label, to: newLabel)
        guard !lines.isEmpty, result.rewritten.count == lines.count else { throw MeetingSpeakerNamingError.transcriptChanged }
        if result.transcript != transcript {
            try writeTranscript(result.transcript, meetingID: meetingID, db: db)
            try Self.followRelabel(from: speaker.label, to: newLabel, transcript: result.transcript, meetingID: meetingID, db: db)
        }
    }

    /// Keeps upstream's own record of who a label is (`meeting_speaker_attributions`, written by
    /// its rename popover and its summary) on the label the transcript now has. Left on the old
    /// name, it would keep that name "in use" for the meeting's other speakers. It becomes a
    /// `manual` one, as upstream's rename makes it, so the next summary leaves the label alone.
    private static func followRelabel(
        from oldLabel: String, to newLabel: String, transcript: String, meetingID: Int64, db: OpaquePointer?
    ) throws {
        guard MeetingSpeakerRewrite.lines(of: oldLabel, in: transcript).isEmpty else { return }
        try voiceExecute("""
            UPDATE meeting_speaker_attributions
            SET display_name = ?, source = ?, confidence = 1, person_id = NULL, updated_at = ?
            WHERE meeting_id = ? AND display_name = ?
            """, [.text(newLabel), .text(SpeakerAttributionSource.manual.rawValue), .real(Date().timeIntervalSince1970),
                  .integer(meetingID), .text(oldLabel)], db: db)
    }

    /// The meeting's rows as its transcript has them now, without storing anything; as stored
    /// while it records or processes (`reconcileSpeakerRows`).
    static func currentSpeakerRows(meetingID: Int64, db: OpaquePointer?) throws -> [MeetingSpeaker] {
        let rows = try speakerRows(meetingID: meetingID, db: db)
        guard !rows.isEmpty, let transcript = try settledTranscript(meetingID: meetingID, db: db) else { return rows }
        return MeetingSpeaker.reconciled(rows, transcript: transcript)
    }

    /// Brings the meeting's rows in line with its transcript as it is now
    /// (`MeetingSpeaker.reconciled`) and stores the result. Every mutation starts here, so none
    /// acts on lines another writer (Edit Transcript, Send's Replace, a sync) replaced. Rows of a
    /// meeting still recording or processing stay as they are: its transcript is not yet the one
    /// they were recorded against. Person ids are written only to clear them, so merges stay
    /// resolvable.
    static func reconcileSpeakerRows(meetingID: Int64, db: OpaquePointer?) throws {
        let rows = try speakerRows(meetingID: meetingID, db: db)
        guard !rows.isEmpty, let transcript = try settledTranscript(meetingID: meetingID, db: db) else { return }
        let current = Dictionary(uniqueKeysWithValues: MeetingSpeaker.reconciled(rows, transcript: transcript).map { ($0.speakerKey, $0) })
        for row in rows where current[row.speakerKey] != row {
            guard let now = current[row.speakerKey] else {
                try voiceExecute("DELETE FROM \(meetingSpeakersTable) WHERE meeting_id = ? AND speaker_key = ?",
                                 [.integer(meetingID), .text(row.speakerKey)], db: db)
                continue
            }
            try voiceExecute("UPDATE \(meetingSpeakersTable) SET label = ?, line_refs = ? WHERE meeting_id = ? AND speaker_key = ?",
                             [.text(now.label), .text(try encodedLineRefs(now.lineRefs)), .integer(meetingID), .text(row.speakerKey)], db: db)
            if now.personID == nil, now.assignment == nil {
                try voiceExecute("""
                    UPDATE \(meetingSpeakersTable) SET person_id = NULL, assigned_by = NULL, score = NULL
                    WHERE meeting_id = ? AND speaker_key = ?
                    """, [.integer(meetingID), .text(row.speakerKey)], db: db)
            }
        }
    }

    /// The transcript of a meeting that is neither deleted nor recording or processing.
    private static func settledTranscript(meetingID: Int64, db: OpaquePointer?) throws -> String? {
        guard let meeting = try voiceRows(
            "SELECT raw_transcript, meeting_status FROM meetings WHERE id = ? AND deleted_at IS NULL",
            [.integer(meetingID)], db: db, map: { ($0.text(0) ?? "", $0.text(1) ?? "") }
        ).first, meeting.1 != MeetingStatus.recording.rawValue, meeting.1 != MeetingStatus.processing.rawValue
        else { return nil }
        return meeting.0
    }

    /// The transcript of a meeting that is neither deleted nor still recording or processing.
    static func editableTranscript(meetingID: Int64, db: OpaquePointer?) throws -> String {
        guard let meeting = try voiceRows(
            "SELECT raw_transcript, meeting_status FROM meetings WHERE id = ? AND deleted_at IS NULL",
            [.integer(meetingID)], db: db, map: { ($0.text(0) ?? "", $0.text(1) ?? "") }
        ).first else { throw DictationStoreError.meetingNotFound(id: meetingID) }
        guard meeting.1 != MeetingStatus.recording.rawValue, meeting.1 != MeetingStatus.processing.rawValue
        else { throw MeetingSpeakerNamingError.meetingBusy }
        return meeting.0
    }

    /// The same columns `updateMeetingTranscript` writes, through the search index's write step.
    func writeTranscript(_ transcript: String, meetingID: Int64, db: OpaquePointer?) throws {
        let notes = try Self.voiceRows("SELECT manual_notes FROM meetings WHERE id = ?", [.integer(meetingID)], db: db) {
            $0.text(0) ?? ""
        }.first ?? ""
        try Self.voiceExecute(
            "UPDATE meetings SET raw_transcript = ?, word_count = ?, updated_at = ?, sync_dirty = 1 WHERE id = ? AND deleted_at IS NULL",
            [.text(transcript), .integer(Int64(Self.countWords(in: transcript) + Self.countWords(in: notes))),
             .real(Date().timeIntervalSince1970), .integer(meetingID)],
            db: db
        )
    }

    /// A name label, or "You" for the person who is you.
    static func isAcceptableLabel(_ label: String, for personID: String, db: OpaquePointer?) throws -> Bool {
        if MeetingSpeakerLabels.isNameLabel(label) { return true }
        guard label == selfLabel, let me = try selfPersonID(db: db) else { return false }
        return try resolvedPersonID(personID, db: db) == me
    }

    static func createSpeakerTables(db: OpaquePointer?) throws {
        try voiceExecute("""
            CREATE TABLE IF NOT EXISTS \(voiceprintsTable) (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                person_id TEXT NOT NULL,
                embedder TEXT NOT NULL,
                dimension INTEGER NOT NULL,
                embedding BLOB NOT NULL,
                channel TEXT NOT NULL,
                speech_seconds REAL NOT NULL,
                origin TEXT NOT NULL,
                source_meeting_id INTEGER,
                source_key TEXT,
                created_at REAL NOT NULL
            )
            """, db: db)
        try voiceExecute("CREATE INDEX IF NOT EXISTS idx_\(voiceprintsTable)_person ON \(voiceprintsTable)(person_id)", db: db)
        try voiceExecute("""
            CREATE TABLE IF NOT EXISTS \(meetingSpeakersTable) (
                meeting_id INTEGER NOT NULL,
                speaker_key TEXT NOT NULL,
                label TEXT NOT NULL,
                channel TEXT NOT NULL,
                embedding BLOB,
                speech_seconds REAL NOT NULL,
                person_id TEXT,
                assigned_by TEXT,
                score REAL,
                embedder TEXT NOT NULL,
                line_refs TEXT NOT NULL DEFAULT '[]',
                updated_at REAL NOT NULL,
                sample_start REAL,
                sample_seconds REAL,
                PRIMARY KEY (meeting_id, speaker_key)
            )
            """, db: db)
        try voiceExecute("""
            CREATE TABLE IF NOT EXISTS \(scanFailuresTable) (
                meeting_id INTEGER PRIMARY KEY,
                failures INTEGER NOT NULL,
                updated_at REAL NOT NULL
            )
            """, db: db)
        try voiceExecute("""
            CREATE TABLE IF NOT EXISTS \(speakerSelfTable) (
                person_id TEXT NOT NULL,
                updated_at REAL NOT NULL
            )
            """, db: db)
        try addSampleColumns(db: db)
    }

    /// A table created before voice samples were stored gains their columns here, the
    /// one time, and every meeting a backfill scan left with no row Alex has decided on goes
    /// back into the backfill queue once to store them: marked in `sampleRescansTable`, so it
    /// is scanned again through the retry path (aligned under its rows' keys; rows and
    /// proposals kept) and leaves the queue after its first good scan, whether or not that
    /// scan finds a voice to sample. Meetings with a row accepted, rejected, named by hand or
    /// named automatically stay as they are, without samples, and so does a marked meeting
    /// the moment one of its rows is decided (`backfillAlignment`). Call inside a transaction.
    static func addSampleColumns(db: OpaquePointer?) throws {
        guard try speakerTableExists(db: db), try !hasSampleColumns(db: db) else { return }
        try voiceExecute("ALTER TABLE \(meetingSpeakersTable) ADD COLUMN sample_start REAL", db: db)
        try voiceExecute("ALTER TABLE \(meetingSpeakersTable) ADD COLUMN sample_seconds REAL", db: db)
        try voiceExecute("""
            CREATE TABLE IF NOT EXISTS \(scanFailuresTable) (
                meeting_id INTEGER PRIMARY KEY,
                failures INTEGER NOT NULL,
                updated_at REAL NOT NULL
            )
            """, db: db)
        try voiceExecute("CREATE TABLE IF NOT EXISTS \(sampleRescansTable) (meeting_id INTEGER PRIMARY KEY)", db: db)
        try voiceExecute("""
            INSERT OR IGNORE INTO \(sampleRescansTable) (meeting_id)
            SELECT meeting_id FROM \(meetingSpeakersTable) GROUP BY meeting_id
            HAVING SUM(channel != ?) = 0 AND SUM(COALESCE(assigned_by, '') IN ('manual', 'auto', 'confirmed', 'rejected')) = 0
            """, [.text(mixChannel)], db: db)
    }

    static func hasSampleColumns(db: OpaquePointer?) throws -> Bool {
        try !voiceRows("SELECT 1 FROM pragma_table_info(?) WHERE name = 'sample_start'",
                       [.text(meetingSpeakersTable)], db: db) { _ in true }.isEmpty
    }

    static func speakerTableExists(db: OpaquePointer?) throws -> Bool {
        try tableExists(meetingSpeakersTable, db: db)
    }

    static func tableExists(_ name: String, db: OpaquePointer?) throws -> Bool {
        try !voiceRows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                       [.text(name)], db: db) { _ in true }.isEmpty
    }

    static func speakerRows(meetingID: Int64, db: OpaquePointer?) throws -> [MeetingSpeaker] {
        guard try speakerTableExists(db: db) else { return [] }
        let sampleColumns = try hasSampleColumns(db: db) ? "sample_start, sample_seconds" : "NULL, NULL"
        let rows = try voiceRows("""
            SELECT speaker_key, label, channel, speech_seconds, person_id, assigned_by, score, line_refs,
                   embedding IS NOT NULL, \(sampleColumns)
            FROM \(meetingSpeakersTable) WHERE meeting_id = ?
            """, [.integer(meetingID)], db: db) { row in
            (key: row.text(0) ?? "", label: row.text(1) ?? "", channel: row.text(2) ?? "", seconds: row.double(3),
             person: row.text(4), assignment: row.text(5).flatMap(MeetingSpeaker.Assignment.init(rawValue:)),
             score: row.optionalDouble(6), lineRefs: row.text(7) ?? "[]", hasVoice: row.int(8) != 0,
             sample: row.optionalDouble(9).flatMap { start in
                 row.optionalDouble(10).map { SpeakerVoiceSample(start: start, seconds: $0) }
             })
        }
        var speakers: [MeetingSpeaker] = []
        for row in rows {
            let person = try row.person.map { try resolvedPersonID($0, db: db) }
            let name = try person.flatMap { id in
                try voiceRows("SELECT display_name FROM meeting_people WHERE id = ?", [.text(id)], db: db) { $0.text(0) }.first ?? nil
            }
            let lineRefs = (try? JSONDecoder().decode([MeetingSpeakerRewrite.LineRef].self, from: Data(row.lineRefs.utf8))) ?? []
            speakers.append(MeetingSpeaker(
                meetingID: meetingID, speakerKey: row.key, label: row.label, channel: row.channel,
                speechSeconds: row.seconds, personID: person, personName: name, assignment: row.assignment,
                score: row.score, lineRefs: lineRefs, hasVoice: row.hasVoice, sample: row.sample
            ))
        }
        return speakers.sorted { speakerOrder($0.speakerKey) < speakerOrder($1.speakerKey) }
    }

    private static func speakerOrder(_ key: String) -> (Int, Int, String) {
        let number = Int(key.split(separator: " ").last ?? "") ?? .max
        return (key.lowercased().hasPrefix("local") ? 1 : 0, number, key)
    }

    /// Writes the row's naming columns, keeping its voice (embedding, speech, embedder) when it exists.
    static func upsertSpeaker(
        meetingID: Int64, key: String, label: String, channel: String, personID: String?,
        assignment: MeetingSpeaker.Assignment?, score: Double?, lineRefs: [MeetingSpeakerRewrite.LineRef], now: Date,
        db: OpaquePointer?
    ) throws {
        try voiceExecute("""
            INSERT INTO \(meetingSpeakersTable)
                (meeting_id, speaker_key, label, channel, speech_seconds, person_id, assigned_by, score, embedder, line_refs, updated_at)
            VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(meeting_id, speaker_key) DO UPDATE SET
                label = excluded.label, person_id = excluded.person_id, assigned_by = excluded.assigned_by,
                score = excluded.score, line_refs = excluded.line_refs, updated_at = excluded.updated_at
            """, [.integer(meetingID), .text(key), .text(label), .text(channel), personID.map(VoiceValue.text) ?? .null,
                  assignment.map { .text($0.rawValue) } ?? .null, score.map(VoiceValue.real) ?? .null,
                  .text(speakerEmbedder), .text(try encodedLineRefs(lineRefs)), .real(now.timeIntervalSince1970)], db: db)
    }

    /// Follows active merges from a person id to the person that now owns it.
    static func resolvedPersonID(_ personID: String, db: OpaquePointer?) throws -> String {
        var current = personID
        var seen: Set<String> = [current]
        while let target = try voiceRows("""
            SELECT target_id FROM meeting_people_merges WHERE source_id = ? AND undone = 0 ORDER BY rowid DESC LIMIT 1
            """, [.text(current)], db: db, map: { $0.text(0) }).first ?? nil, seen.insert(target).inserted {
            current = target
        }
        return current
    }

    // MARK: - SQLite helpers (blob-capable)

    enum VoiceValue {
        case text(String), integer(Int64), real(Double), blob(Data), null
    }

    struct VoiceRow {
        let statement: OpaquePointer?
        func text(_ index: Int32) -> String? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL,
                  let text = sqlite3_column_text(statement, index) else { return nil }
            return String(cString: text)
        }
        func double(_ index: Int32) -> Double { sqlite3_column_double(statement, index) }
        func optionalDouble(_ index: Int32) -> Double? {
            sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
        }
        func int(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
        func blob(_ index: Int32) -> Data? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL,
                  let bytes = sqlite3_column_blob(statement, index) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        }
    }

    static func voiceRows<T>(
        _ sql: String, _ values: [VoiceValue] = [], db: OpaquePointer?, map: (VoiceRow) throws -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw voiceError(db) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, transient)
            case .integer(let integer): sqlite3_bind_int64(statement, index, integer)
            case .real(let real): sqlite3_bind_double(statement, index, real)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        var result: [T] = []
        while true {
            let status = try GlobalSearchIndex.stepSourceWrite(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else { throw voiceError(db) }
            result.append(try map(VoiceRow(statement: statement)))
        }
    }

    static func voiceExecute(_ sql: String, _ values: [VoiceValue] = [], db: OpaquePointer?) throws {
        _ = try voiceRows(sql, values, db: db) { _ in () }
    }

    static func voiceTransaction<T>(db: OpaquePointer?, _ operation: () throws -> T) throws -> T {
        try voiceExecute("BEGIN IMMEDIATE", db: db)
        do {
            let result = try operation()
            try voiceExecute("COMMIT", db: db)
            return result
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private static func voiceError(_ db: OpaquePointer?) -> NSError {
        NSError(domain: "MuesliDB", code: Int(sqlite3_extended_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }
}
