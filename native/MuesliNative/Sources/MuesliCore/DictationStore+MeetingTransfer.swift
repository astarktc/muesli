import Foundation
import SQLite3

/// Reads a meeting's full record for sending, and writes a received one, each through one
/// connection; the write is one transaction (folders, meeting row and people together). Column
/// semantics follow `insertMeeting`: sync bookkeeping is marked dirty and `updated_at` is now,
/// so the search, chat and Insights triggers and caches treat it like any local edit.
extension DictationStore {
    struct MeetingTransferSnapshot {
        var meeting: MeetingTransferManifest.Meeting
        var folderPath: [String]
        var participants: [MeetingTransferManifest.Participant]
        var savedRecordingPath: String?
    }

    struct MeetingTransferReplacement {
        var meetingID: Int64
        var placedFolderID: Int64?
    }

    private static let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    func meetingTransferSnapshot(id: Int64) throws -> MeetingTransferSnapshot? {
        try withChatDatabase { db in
            let sql = """
            SELECT title, start_time, end_time, duration_seconds, raw_transcript, formatted_notes,
                   manual_notes, word_count, meeting_status, source, selected_template_id,
                   selected_template_name, selected_template_kind, selected_template_prompt,
                   calendar_event_id, calendar_occurrence_key, calendar_source, calendar_id,
                   calendar_series_id, calendar_occurrence_start, visual_context,
                   saved_recording_path, folder_id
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
                visualContext: optional(20)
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

    /// True when the meeting row exists and is not soft-deleted.
    func meetingTransferTargetExists(id: Int64) throws -> Bool {
        try withChatDatabase { db in
            let statement = try Self.transferPrepare("SELECT 1 FROM meetings WHERE id = ? AND deleted_at IS NULL", db: db)
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, id)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw Self.transferError(db)
            }
        }
    }

    /// Inserts the meeting, or updates `replacing` in place. Returns the local meeting id and the
    /// folder it was filed in.
    func applyTransferredMeeting(
        _ manifest: MeetingTransferManifest,
        savedRecordingPath: String?,
        replacing: MeetingTransferReplacement?,
        now: Date = Date()
    ) throws -> (meetingID: Int64, folderID: Int64?) {
        try withChatDatabase { db in
            try Self.transferExec("BEGIN IMMEDIATE", db: db)
            var committed = false
            defer { if !committed { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }

            let senderFolderID = try Self.transferResolveFolderPath(manifest.folderPath, db: db)
            let meetingID: Int64
            let folderID: Int64?
            if let replacing {
                let currentFolder = try Self.transferCurrentFolder(meetingID: replacing.meetingID, db: db)
                // Keep a move made on this Mac; otherwise follow the sender's folder.
                folderID = currentFolder == replacing.placedFolderID ? senderFolderID : currentFolder
                try Self.transferUpdateMeeting(
                    id: replacing.meetingID, manifest.meeting, folderID: folderID,
                    savedRecordingPath: savedRecordingPath, now: now, db: db
                )
                meetingID = replacing.meetingID
                let clear = try Self.transferPrepare("DELETE FROM meeting_participants WHERE meeting_id = ?", db: db)
                defer { sqlite3_finalize(clear) }
                sqlite3_bind_int64(clear, 1, meetingID)
                guard sqlite3_step(clear) == SQLITE_DONE else { throw Self.transferError(db) }
            } else {
                folderID = senderFolderID
                meetingID = try Self.transferInsertMeeting(
                    manifest.meeting, folderID: folderID, savedRecordingPath: savedRecordingPath, now: now, db: db
                )
            }
            try Self.transferInsertParticipants(manifest.participants, meetingID: meetingID, db: db)

            try Self.transferExec("COMMIT", db: db)
            committed = true
            return (meetingID, folderID)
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

    private static func transferParticipants(meetingID: Int64, db: OpaquePointer?) throws -> [MeetingTransferManifest.Participant] {
        let statement = try transferPrepare("""
            SELECT participant_identifier, display_name, email_address, insertion_order, source, is_suppressed
            FROM meeting_participants WHERE meeting_id = ?
            ORDER BY insertion_order, participant_identifier
            """, db: db)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        var participants: [MeetingTransferManifest.Participant] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                participants.append(.init(
                    identifier: transferText(statement, 0) ?? "",
                    displayName: transferText(statement, 1) ?? "",
                    emailAddress: transferText(statement, 2),
                    insertionOrder: Int(sqlite3_column_int64(statement, 3)),
                    source: transferText(statement, 4) ?? "manual",
                    isSuppressed: sqlite3_column_int(statement, 5) != 0
                ))
            case SQLITE_DONE:
                return participants
            default:
                throw transferError(db)
            }
        }
    }

    private static func transferCurrentFolder(meetingID: Int64, db: OpaquePointer?) throws -> Int64? {
        let statement = try transferPrepare("SELECT folder_id FROM meetings WHERE id = ?", db: db)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, meetingID)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw DictationStoreError.meetingNotFound(id: meetingID) }
        return sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 0)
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
        "folder_id", "updated_at",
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

    private static func transferInsertParticipants(
        _ participants: [MeetingTransferManifest.Participant],
        meetingID: Int64,
        db: OpaquePointer?
    ) throws {
        guard !participants.isEmpty else { return }
        let statement = try transferPrepare("""
            INSERT OR REPLACE INTO meeting_participants
            (meeting_id, participant_identifier, display_name, email_address, insertion_order, source, is_suppressed)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, db: db)
        defer { sqlite3_finalize(statement) }
        for participant in participants {
            let identifier = participant.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = participant.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !identifier.isEmpty, !name.isEmpty else { continue }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            sqlite3_bind_int64(statement, 1, meetingID)
            transferBind(identifier, 2, statement)
            transferBind(name, 3, statement)
            transferBind(participant.emailAddress, 4, statement)
            sqlite3_bind_int64(statement, 5, Int64(participant.insertionOrder))
            transferBind(participant.source == "calendar" ? "calendar" : "manual", 6, statement)
            sqlite3_bind_int(statement, 7, participant.isSuppressed ? 1 : 0)
            guard try GlobalSearchIndex.stepSourceWrite(statement) == SQLITE_DONE else { throw transferError(db) }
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
