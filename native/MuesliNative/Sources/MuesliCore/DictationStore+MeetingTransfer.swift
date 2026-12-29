import Foundation
import SQLite3

/// Where a received meeting came from: one row of `muesli_transfer_origins`, a table of Send to's
/// own (not upstream's; created lazily by this file, never by `migrateIfNeeded`).
public struct MeetingTransferOrigin: Equatable, Sendable {
    public var originInstanceID: String
    public var originMeetingID: Int64
    /// The sender's name, shown as "Sent from <name>".
    public var originName: String
    public var localMeetingID: Int64
    /// The folder the sender's folder path resolved to at the latest send: the sender-controlled
    /// baseline. A re-send refiles the meeting only while it still sits there, so a move made on
    /// this Mac is kept through every later replace.
    public var senderFolderID: Int64?
    /// The recording this install wrote for the meeting, replaced on a re-send.
    public var recordingPath: String?
    public var receivedAt: Date
    public var updatedAt: Date
}

/// Reads a meeting's full record for sending, and writes a received one, each through one
/// connection; the write is one transaction (folders, meeting row, people and the origin mapping
/// together). Column semantics follow `insertMeeting`: sync bookkeeping is marked dirty and
/// `updated_at` is now, so the search, chat and Insights triggers and caches treat it like any
/// local edit.
extension DictationStore {
    struct MeetingTransferSnapshot {
        var meeting: MeetingTransferManifest.Meeting
        var folderPath: [String]
        /// Each snapshot with this Mac's person id, which `MeetingTransfer.portableParticipants`
        /// keeps out of the bundle.
        var participants: [(participant: MeetingTransferManifest.Participant, personID: String?)]
        var savedRecordingPath: String?
    }

    enum MeetingTransferReceiveOutcome: Equatable {
        /// Already here and not replaced; nothing was written.
        case alreadyReceived(meetingID: Int64)
        case created(meetingID: Int64)
        /// Updated in place; `replacedRecordingPath` is the recording this install wrote for the
        /// previous copy, now unused.
        case updated(meetingID: Int64, replacedRecordingPath: String?)
    }

    static let transferOriginsTable = "muesli_transfer_origins"

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func meetingTransferSnapshot(id: Int64) throws -> MeetingTransferSnapshot? {
        try withChatDatabase { db in
            let sql = """
            SELECT title, start_time, end_time, duration_seconds, raw_transcript, formatted_notes,
                   manual_notes, word_count, meeting_status, source, selected_template_id,
                   selected_template_name, selected_template_kind, selected_template_prompt,
                   calendar_event_id, calendar_occurrence_key, calendar_source, calendar_id,
                   calendar_series_id, calendar_occurrence_start, visual_context,
                   saved_recording_path, folder_id, notes_layout_version, previous_notes
            FROM meetings WHERE id = ? AND deleted_at IS NULL
            """
            let statement = try Self.transferPrepare(sql, db: db)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, id)
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW else {
                if step == SQLITE_DONE { return nil }
                throw Self.transferError(db)
            }
            let text = { (index: Int32) in Self.transferText(statement, index) ?? "" }
            let optional = { (index: Int32) in Self.transferText(statement, index) }
            let meeting = MeetingTransferManifest.Meeting(
                originMeetingID: id,
                title: text(0),
                startTime: text(1),
                endTime: optional(2),
                durationSeconds: sqlite3_column_double(statement, 3),
                rawTranscript: text(4),
                formattedNotes: text(5),
                manualNotes: text(6),
                wordCount: Int(sqlite3_column_int64(statement, 7)),
                status: text(8),
                source: text(9),
                selectedTemplateID: optional(10),
                selectedTemplateName: optional(11),
                selectedTemplateKind: optional(12),
                selectedTemplatePrompt: optional(13),
                calendarEventID: optional(14),
                calendarOccurrenceKey: optional(15),
                calendarSource: optional(16),
                calendarID: optional(17),
                calendarSeriesID: optional(18),
                calendarOccurrenceStart: sqlite3_column_type(statement, 19) == SQLITE_NULL
                    ? nil : sqlite3_column_double(statement, 19),
                visualContext: optional(20),
                notesLayoutVersion: Int(sqlite3_column_int64(statement, 23)),
                previousNotes: optional(24)
            )
            let recordingPath = optional(21)
            let folderID: Int64? = sqlite3_column_type(statement, 22) == SQLITE_NULL
                ? nil : sqlite3_column_int64(statement, 22)
            return MeetingTransferSnapshot(
                meeting: meeting,
                folderPath: try Self.transferFolderPath(folderID, db: db),
                participants: try Self.transferParticipants(meetingID: id, db: db),
                savedRecordingPath: recordingPath
            )
        }
    }

    /// Every received meeting that is still here (not deleted).
    public func meetingTransferOrigins() throws -> [MeetingTransferOrigin] {
        try withChatDatabase { db in
            guard try Self.transferOriginsTableExists(db: db) else { return [] }
            let statement = try Self.transferPrepare("""
                SELECT \(Self.transferOriginColumns("o.")) FROM \(Self.transferOriginsTable) o
                JOIN meetings m ON m.id = o.local_meeting_id AND m.deleted_at IS NULL
                ORDER BY o.local_meeting_id
                """, db: db)
            defer { sqlite3_finalize(statement) }
            var origins: [MeetingTransferOrigin] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: origins.append(Self.transferOrigin(statement))
                case SQLITE_DONE: return origins
                default: throw Self.transferError(db)
                }
            }
        }
    }

    /// Origin meeting ids from one sending install that are still here (not deleted).
    func meetingTransferInventory(originInstanceID: String) throws -> [Int64] {
        try meetingTransferOrigins()
            .filter { $0.originInstanceID == originInstanceID }
            .map(\.originMeetingID)
            .sorted()
    }

    /// Imports a received meeting in one `BEGIN IMMEDIATE` transaction: the duplicate check,
    /// the busy check, the folders, the meeting row (inserted, or updated in place on a replace),
    /// its people and the origin mapping. A replace is refused while this Mac is recording,
    /// resuming or transcribing the meeting, and a bundle without a recording keeps the one here.
    func receiveTransferredMeeting(
        _ manifest: MeetingTransferManifest,
        savedRecordingPath: String?,
        replaceExisting: Bool,
        receiverName: String,
        now: Date = Date(),
        beforeCommit: (() throws -> Void)? = nil
    ) throws -> MeetingTransferReceiveOutcome {
        try withChatDatabase { db in
            try Self.transferExec("BEGIN IMMEDIATE", db: db)
            var finished = false
            defer { if !finished { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
            try Self.transferExec("""
                CREATE TABLE IF NOT EXISTS \(Self.transferOriginsTable) (
                    origin_instance_id TEXT NOT NULL,
                    origin_meeting_id INTEGER NOT NULL,
                    origin_name TEXT NOT NULL,
                    local_meeting_id INTEGER NOT NULL,
                    sender_folder_id INTEGER,
                    recording_path TEXT,
                    received_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (origin_instance_id, origin_meeting_id)
                )
                """, db: db)
            try Self.transferExec(
                "CREATE INDEX IF NOT EXISTS \(Self.transferOriginsTable)_local ON \(Self.transferOriginsTable)(local_meeting_id)",
                db: db
            )

            // The mapping counts only while its meeting is still here; a meeting deleted on this
            // Mac arrives again as new, and its mapping row is overwritten.
            var existing: MeetingTransferOrigin?
            var existingMeeting: (status: String, title: String, folderID: Int64?, recordingPath: String?)?
            if let origin = try Self.transferOrigin(
                instanceID: manifest.origin.instanceID, meetingID: manifest.meeting.originMeetingID, db: db
            ), let meeting = try Self.transferLiveMeeting(id: origin.localMeetingID, db: db) {
                existing = origin
                existingMeeting = meeting
            }

            if let existing, !replaceExisting {
                try Self.transferExec("ROLLBACK", db: db)
                finished = true
                return .alreadyReceived(meetingID: existing.localMeetingID)
            }
            if let existingMeeting,
               existingMeeting.status == MeetingStatus.recording.rawValue
                || existingMeeting.status == MeetingStatus.processing.rawValue {
                throw MeetingTransferError.meetingBusy(
                    title: existingMeeting.title.isEmpty ? "The meeting" : existingMeeting.title,
                    receiverName: receiverName
                )
            }

            let senderFolderID = try Self.transferResolveFolderPath(manifest.folderPath, db: db)
            let meetingID: Int64
            var recordingPath = savedRecordingPath
            // The folder a send last placed the meeting in. A send that keeps a move made on this
            // Mac places nothing, so the baseline stays and the move keeps winning, even after the
            // sender's folder happens to match it and later moves on.
            var placedFolderID = senderFolderID
            if let existing, let existingMeeting {
                // Keep a move made on this Mac; otherwise follow the sender's folder.
                let followsSender = existingMeeting.folderID == existing.senderFolderID
                let folderID = followsSender ? senderFolderID : existingMeeting.folderID
                if !followsSender { placedFolderID = existing.senderFolderID }
                // A bundle without a recording never erases the one here.
                if recordingPath == nil { recordingPath = existingMeeting.recordingPath }
                try Self.transferUpdateMeeting(
                    id: existing.localMeetingID, manifest.meeting, folderID: folderID,
                    savedRecordingPath: recordingPath, now: now, db: db
                )
                meetingID = existing.localMeetingID
                let clear = try Self.transferPrepare("DELETE FROM meeting_participants WHERE meeting_id = ?", db: db)
                defer { sqlite3_finalize(clear) }
                sqlite3_bind_int64(clear, 1, meetingID)
                guard sqlite3_step(clear) == SQLITE_DONE else { throw Self.transferError(db) }
                // Upstream's speaker attributions describe the transcript just replaced.
                let attributions = try Self.transferPrepare("DELETE FROM meeting_speaker_attributions WHERE meeting_id = ?", db: db)
                defer { sqlite3_finalize(attributions) }
                sqlite3_bind_int64(attributions, 1, meetingID)
                guard sqlite3_step(attributions) == SQLITE_DONE else { throw Self.transferError(db) }
            } else {
                meetingID = try Self.transferInsertMeeting(
                    manifest.meeting, folderID: senderFolderID, savedRecordingPath: recordingPath, now: now, db: db
                )
            }
            try transferWriteParticipants(manifest.participants, meetingID: meetingID, db: db)

            let ownRecording = savedRecordingPath ?? existing?.recordingPath
            try Self.transferUpsertOrigin(MeetingTransferOrigin(
                originInstanceID: manifest.origin.instanceID,
                originMeetingID: manifest.meeting.originMeetingID,
                originName: manifest.origin.name,
                localMeetingID: meetingID,
                senderFolderID: placedFolderID,
                recordingPath: ownRecording,
                receivedAt: existing?.receivedAt ?? now,
                updatedAt: now
            ), db: db)

            try beforeCommit?()
            try Self.transferExec("COMMIT", db: db)
            finished = true
            guard let existing else { return .created(meetingID: meetingID) }
            let replaced = existing.recordingPath.flatMap { $0 == ownRecording ? nil : $0 }
            return .updated(meetingID: meetingID, replacedRecordingPath: replaced)
        }
    }

    // MARK: - Reads

    private static func transferFolderPath(_ folderID: Int64?, db: OpaquePointer?) throws -> [String] {
        guard var current = folderID else { return [] }
        let statement = try transferPrepare("SELECT name, parent_id FROM meeting_folders WHERE id = ?", db: db)
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        var seen = Set<Int64>()
        while seen.insert(current).inserted {
            sqlite3_reset(statement)
            sqlite3_bind_int64(statement, 1, current)
            guard sqlite3_step(statement) == SQLITE_ROW else { break }
            names.insert(transferText(statement, 0) ?? "", at: 0)
            guard sqlite3_column_type(statement, 1) != SQLITE_NULL else { break }
            current = sqlite3_column_int64(statement, 1)
        }
        return names
    }

    /// The meeting's participant snapshots. `person` numbers the sender's people in order of
    /// appearance, so the receiver can keep two snapshots of one person together without
    /// learning the sender's person ids.
    private static func transferParticipants(
        meetingID: Int64, db: OpaquePointer?
    ) throws -> [(participant: MeetingTransferManifest.Participant, personID: String?)] {
        let statement = try transferPrepare("""
            SELECT participant_identifier, display_name, email_address, insertion_order, source, is_suppressed, person_id
            FROM meeting_participants WHERE meeting_id = ?
            ORDER BY insertion_order, participant_identifier
            """, db: db)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        var participants: [(participant: MeetingTransferManifest.Participant, personID: String?)] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                participants.append((MeetingTransferManifest.Participant(
                    identifier: transferText(statement, 0) ?? "",
                    displayName: transferText(statement, 1) ?? "",
                    emailAddress: transferText(statement, 2),
                    insertionOrder: Int(sqlite3_column_int64(statement, 3)),
                    source: transferText(statement, 4) ?? "manual",
                    isSuppressed: sqlite3_column_int(statement, 5) != 0,
                    // Set from the person id by `MeetingTransfer.portableParticipants`.
                    person: ""
                ), transferText(statement, 6)))
            case SQLITE_DONE:
                return participants
            default:
                throw transferError(db)
            }
        }
    }

    /// The meeting's status, title, folder and recording, or nil when it is gone or deleted.
    private static func transferLiveMeeting(
        id: Int64, db: OpaquePointer?
    ) throws -> (status: String, title: String, folderID: Int64?, recordingPath: String?)? {
        let statement = try transferPrepare(
            "SELECT meeting_status, title, folder_id, saved_recording_path FROM meetings WHERE id = ? AND deleted_at IS NULL",
            db: db
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return (
                transferText(statement, 0) ?? "",
                transferText(statement, 1) ?? "",
                sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2),
                transferText(statement, 3)
            )
        case SQLITE_DONE:
            return nil
        default:
            throw transferError(db)
        }
    }

    private static func transferOriginsTableExists(db: OpaquePointer?) throws -> Bool {
        let statement = try transferPrepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", db: db)
        defer { sqlite3_finalize(statement) }
        transferBind(transferOriginsTable, 1, statement)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw transferError(db)
        }
    }

    private static func transferOriginColumns(_ prefix: String = "") -> String {
        ["origin_instance_id", "origin_meeting_id", "origin_name", "local_meeting_id", "sender_folder_id",
         "recording_path", "received_at", "updated_at"].map { prefix + $0 }.joined(separator: ", ")
    }

    private static func transferOrigin(_ statement: OpaquePointer?) -> MeetingTransferOrigin {
        MeetingTransferOrigin(
            originInstanceID: transferText(statement, 0) ?? "",
            originMeetingID: sqlite3_column_int64(statement, 1),
            originName: transferText(statement, 2) ?? "",
            localMeetingID: sqlite3_column_int64(statement, 3),
            senderFolderID: sqlite3_column_type(statement, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 4),
            recordingPath: transferText(statement, 5),
            receivedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)),
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 7))
        )
    }

    private static func transferOrigin(instanceID: String, meetingID: Int64, db: OpaquePointer?) throws -> MeetingTransferOrigin? {
        let statement = try transferPrepare(
            "SELECT \(transferOriginColumns()) FROM \(transferOriginsTable) WHERE origin_instance_id = ? AND origin_meeting_id = ?",
            db: db
        )
        defer { sqlite3_finalize(statement) }
        transferBind(instanceID, 1, statement)
        sqlite3_bind_int64(statement, 2, meetingID)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return transferOrigin(statement)
        case SQLITE_DONE: return nil
        default: throw transferError(db)
        }
    }

    // MARK: - Writes

    /// Finds or creates each folder level by name, like the sidebar's own folders.
    private static func transferResolveFolderPath(_ path: [String], db: OpaquePointer?) throws -> Int64? {
        var parent: Int64?
        for rawName in path {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let find = try transferPrepare(
                "SELECT id FROM meeting_folders WHERE name = ? AND parent_id IS ? ORDER BY id LIMIT 1", db: db
            )
            defer { sqlite3_finalize(find) }
            transferBind(name, 1, find)
            transferBind(parent, 2, find)
            switch sqlite3_step(find) {
            case SQLITE_ROW:
                parent = sqlite3_column_int64(find, 0)
            case SQLITE_DONE:
                let create = try transferPrepare("INSERT INTO meeting_folders (name, parent_id) VALUES (?, ?)", db: db)
                defer { sqlite3_finalize(create) }
                transferBind(name, 1, create)
                transferBind(parent, 2, create)
                guard try GlobalSearchIndex.stepSourceWrite(create) == SQLITE_DONE else { throw transferError(db) }
                parent = sqlite3_last_insert_rowid(db)
            default:
                throw transferError(db)
            }
        }
        return parent
    }

    private static let transferMeetingColumns = [
        "title", "start_time", "end_time", "duration_seconds", "raw_transcript", "formatted_notes",
        "manual_notes", "word_count", "meeting_status", "source", "selected_template_id",
        "selected_template_name", "selected_template_kind", "selected_template_prompt",
        "calendar_event_id", "calendar_occurrence_key", "calendar_source", "calendar_id",
        "calendar_series_id", "calendar_occurrence_start", "visual_context", "saved_recording_path",
        "folder_id", "updated_at", "notes_layout_version", "previous_notes",
    ]

    private static func transferBindMeeting(
        _ meeting: MeetingTransferManifest.Meeting,
        folderID: Int64?,
        savedRecordingPath: String?,
        now: Date,
        statement: OpaquePointer?
    ) {
        transferBind(meeting.title, 1, statement)
        transferBind(meeting.startTime, 2, statement)
        transferBind(meeting.endTime, 3, statement)
        sqlite3_bind_double(statement, 4, meeting.durationSeconds)
        transferBind(meeting.rawTranscript, 5, statement)
        transferBind(meeting.formattedNotes, 6, statement)
        transferBind(meeting.manualNotes, 7, statement)
        sqlite3_bind_int64(statement, 8, Int64(meeting.wordCount))
        transferBind(MeetingStatus(rawValue: meeting.status)?.rawValue ?? MeetingStatus.completed.rawValue, 9, statement)
        transferBind(MeetingSource(rawValue: meeting.source)?.rawValue ?? MeetingSource.meeting.rawValue, 10, statement)
        transferBind(meeting.selectedTemplateID, 11, statement)
        transferBind(meeting.selectedTemplateName, 12, statement)
        transferBind(meeting.selectedTemplateKind, 13, statement)
        transferBind(meeting.selectedTemplatePrompt, 14, statement)
        transferBind(meeting.calendarEventID, 15, statement)
        transferBind(meeting.calendarOccurrenceKey, 16, statement)
        transferBind(meeting.calendarSource, 17, statement)
        transferBind(meeting.calendarID, 18, statement)
        transferBind(meeting.calendarSeriesID, 19, statement)
        if let start = meeting.calendarOccurrenceStart {
            sqlite3_bind_double(statement, 20, start)
        } else {
            sqlite3_bind_null(statement, 20)
        }
        transferBind(meeting.visualContext, 21, statement)
        transferBind(savedRecordingPath, 22, statement)
        transferBind(folderID, 23, statement)
        sqlite3_bind_double(statement, 24, now.timeIntervalSince1970)
        sqlite3_bind_int64(statement, 25, meeting.notesLayoutVersion == 1 ? 1 : 0)
        transferBind(meeting.previousNotes, 26, statement)
    }

    private static func transferInsertMeeting(
        _ meeting: MeetingTransferManifest.Meeting,
        folderID: Int64?,
        savedRecordingPath: String?,
        now: Date,
        db: OpaquePointer?
    ) throws -> Int64 {
        let columns = transferMeetingColumns.joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: transferMeetingColumns.count).joined(separator: ", ")
        let statement = try transferPrepare(
            "INSERT INTO meetings (\(columns), sync_dirty) VALUES (\(placeholders), 1)", db: db
        )
        defer { sqlite3_finalize(statement) }
        transferBindMeeting(meeting, folderID: folderID, savedRecordingPath: savedRecordingPath, now: now, statement: statement)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw transferError(db) }
        return sqlite3_last_insert_rowid(db)
    }

    private static func transferUpdateMeeting(
        id: Int64,
        _ meeting: MeetingTransferManifest.Meeting,
        folderID: Int64?,
        savedRecordingPath: String?,
        now: Date,
        db: OpaquePointer?
    ) throws {
        let assignments = transferMeetingColumns.map { "\($0) = ?" }.joined(separator: ", ")
        let statement = try transferPrepare(
            "UPDATE meetings SET \(assignments), sync_dirty = 1 WHERE id = ? AND deleted_at IS NULL", db: db
        )
        defer { sqlite3_finalize(statement) }
        transferBindMeeting(meeting, folderID: folderID, savedRecordingPath: savedRecordingPath, now: now, statement: statement)
        sqlite3_bind_int64(statement, Int32(transferMeetingColumns.count + 1), id)
        guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw transferError(db) }
        guard sqlite3_changes(db) > 0 else { throw DictationStoreError.meetingNotFound(id: id) }
    }

    private static func transferUpsertOrigin(_ origin: MeetingTransferOrigin, db: OpaquePointer?) throws {
        let statement = try transferPrepare(
            "INSERT OR REPLACE INTO \(transferOriginsTable) (\(transferOriginColumns())) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            db: db
        )
        defer { sqlite3_finalize(statement) }
        transferBind(origin.originInstanceID, 1, statement)
        sqlite3_bind_int64(statement, 2, origin.originMeetingID)
        transferBind(origin.originName, 3, statement)
        sqlite3_bind_int64(statement, 4, origin.localMeetingID)
        transferBind(origin.senderFolderID, 5, statement)
        transferBind(origin.recordingPath, 6, statement)
        sqlite3_bind_double(statement, 7, origin.receivedAt.timeIntervalSince1970)
        sqlite3_bind_double(statement, 8, origin.updatedAt.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw transferError(db) }
    }

    /// Writes the received snapshots through the store's own participant path, as a local write
    /// does: each snapshot resolves to a person of this Mac (by its identifier, else a new one) and
    /// its emails join that person's. Snapshots the sender held as one person join the person this
    /// Mac already knows for one of them, or for the sender's person from an earlier meeting, as
    /// "use an existing person" does; snapshots this Mac already holds as different people are
    /// never merged. For a person with a non-calendar snapshot, the sender's opaque person id
    /// becomes one more identifier of that person, so the next meeting with them finds it. A
    /// calendar-only person needs none (its `calendar:`/`email:` identifiers travel as they are)
    /// and gets none, because any other identifier would stop its name following attendee edits.
    /// People data stays this Mac's own.
    private func transferWriteParticipants(
        _ participants: [MeetingTransferManifest.Participant],
        meetingID: Int64,
        db: OpaquePointer?
    ) throws {
        let snapshots = participants.compactMap { participant -> (MeetingTransferManifest.Participant, String, String)? in
            let identifier = participant.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty, !name.isEmpty, !participant.person.isEmpty else { return nil }
            return (participant, identifier, name)
        }
        var personIDs: [String: String] = [:]
        for (participant, identifier, _) in snapshots where personIDs[participant.person] == nil {
            personIDs[participant.person] = try Self.transferKnownPerson(identifier: identifier, db: db)
        }
        for (participant, _, _) in snapshots where personIDs[participant.person] == nil {
            personIDs[participant.person] = try Self.transferKnownPerson(identifier: participant.person, db: db)
        }
        var aliased = Set<String>()
        let needsAlias = Set(snapshots.compactMap { participant, identifier, _ in
            identifier.hasPrefix("calendar:") || identifier.hasPrefix("email:") ? nil : participant.person
        })
        for (participant, identifier, name) in snapshots {
            let draft = MeetingParticipantDraft(
                participantIdentifier: identifier,
                displayName: name,
                emailAddress: participant.emailAddress,
                personID: personIDs[participant.person]
            )
            try upsertMeetingParticipants(
                meetingID: meetingID,
                participants: [draft],
                source: participant.source == "calendar" ? .calendar : .manual,
                db: db
            )
            if personIDs[participant.person] == nil {
                personIDs[participant.person] = try Self.transferParticipantPerson(
                    meetingID: meetingID, identifier: identifier, db: db
                )
            }
            if participant.isSuppressed {
                try suppressMeetingParticipant(meetingID: meetingID, participantIdentifier: identifier, db: db)
            }
            if needsAlias.contains(participant.person), let person = personIDs[participant.person],
               aliased.insert(participant.person).inserted {
                _ = try resolveMeetingPerson(
                    MeetingParticipantDraft(participantIdentifier: participant.person, displayName: name, personID: person), db: db
                )
            }
        }
    }

    /// The person this Mac already resolves a source identifier to, if any.
    private static func transferKnownPerson(identifier: String, db: OpaquePointer?) throws -> String? {
        let statement = try transferPrepare("SELECT person_id FROM meeting_person_identifiers WHERE identifier = ?", db: db)
        defer { sqlite3_finalize(statement) }
        transferBind(identifier, 1, statement)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return transferText(statement, 0)
        case SQLITE_DONE: return nil
        default: throw transferError(db)
        }
    }

    private static func transferParticipantPerson(meetingID: Int64, identifier: String, db: OpaquePointer?) throws -> String? {
        let statement = try transferPrepare(
            "SELECT person_id FROM meeting_participants WHERE meeting_id = ? AND participant_identifier = ?", db: db
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        transferBind(identifier, 2, statement)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return transferText(statement, 0)
        case SQLITE_DONE: return nil
        default: throw transferError(db)
        }
    }

    // MARK: - SQLite helpers

    private static func transferPrepare(_ sql: String, db: OpaquePointer?) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw transferError(db) }
        return statement
    }

    private static func transferExec(_ sql: String, db: OpaquePointer?) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw transferError(db) }
    }

    private static func transferError(_ db: OpaquePointer?) -> NSError {
        NSError(domain: "MuesliDB", code: Int(sqlite3_extended_errcode(db)),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
    }

    private static func transferText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }

    private static func transferBind(_ value: String?, _ index: Int32, _ statement: OpaquePointer?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, transientDestructor)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private static func transferBind(_ value: Int64?, _ index: Int32, _ statement: OpaquePointer?) {
        if let value {
            sqlite3_bind_int64(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }
}
