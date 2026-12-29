import CryptoKit
import Darwin
import notify
import Foundation
import SystemConfiguration

/// Who sent a meeting: the per-install id is the identity; the name is what the receiver shows.
public struct MeetingTransferIdentity: Codable, Equatable, Sendable {
    public var instanceID: String
    public var name: String

    public init(instanceID: String, name: String) {
        self.instanceID = instanceID
        self.name = name
    }
}

/// `meeting.json` inside a transfer bundle. The bundle is a directory holding this manifest and,
/// when the meeting has a saved recording, that file. The receiver accepts only the exact
/// transfer format it was built with; the app version is informational, so sending keeps
/// working while two Macs run different builds of the same format.
public struct MeetingTransferManifest: Codable, Equatable, Sendable {
    public struct Meeting: Codable, Equatable, Sendable {
        public var originMeetingID: Int64
        public var title: String
        public var startTime: String
        public var endTime: String?
        public var durationSeconds: Double
        public var rawTranscript: String
        public var formattedNotes: String
        public var manualNotes: String
        public var wordCount: Int
        public var status: String
        public var source: String
        public var selectedTemplateID: String?
        public var selectedTemplateName: String?
        public var selectedTemplateKind: String?
        public var selectedTemplatePrompt: String?
        public var calendarEventID: String?
        public var calendarOccurrenceKey: String?
        public var calendarSource: String?
        public var calendarID: String?
        public var calendarSeriesID: String?
        public var calendarOccurrenceStart: Double?
        public var visualContext: String?
        /// Upstream's note layout: 1 keeps the user's notes apart from the summary, 0 is the
        /// older combined document.
        public var notesLayoutVersion: Int
        /// The user's notes from before the meeting moved to layout 1.
        public var previousNotes: String?
    }

    /// One source snapshot of a person in the meeting, as `meeting_participants` holds it. The
    /// sender's People identities, merges and Contacts identifiers stay on the sender.
    public struct Participant: Codable, Equatable, Sendable {
        /// The snapshot's own identity, one per source: as is for a calendar attendee, else an
        /// opaque id of the sender's source identifier, the same in every bundle.
        public var identifier: String
        public var displayName: String
        public var emailAddress: String?
        public var insertionOrder: Int
        public var source: String
        public var isSuppressed: Bool
        /// Snapshots with the same value are one person on the sender: an opaque id of the
        /// sender's person, the same for every meeting sent, never the person id itself.
        public var person: String
    }

    /// An image the meeting's notes show, under the sender's file name (`<UUID>.image` or, from
    /// older builds, `<UUID>.jpg`), which the notes refer to by its UUID.
    public struct NoteImage: Codable, Equatable, Sendable {
        public var fileName: String
        public var byteCount: Int64
        public var sha256: String
    }

    public struct Recording: Codable, Equatable, Sendable {
        /// File name inside the bundle.
        public var fileName: String
        /// The sender's file name, reused (with a unique suffix) in the receiver's recordings folder.
        public var originalFileName: String
        public var byteCount: Int64
        public var sha256: String
    }

    public var formatVersion: Int
    public var appVersion: String
    public var origin: MeetingTransferIdentity
    public var sentAt: Date
    public var meeting: Meeting
    /// Folder names from the top level down; empty when the meeting is unfiled.
    public var folderPath: [String]
    public var participants: [Participant]
    public var recording: Recording?
    public var noteImages: [NoteImage]
}

public enum MeetingTransferError: Error, LocalizedError, Equatable {
    case meetingNotFound(Int64)
    case meetingNotSendable(String)
    /// The meeting has a saved recording, but its file is gone from this Mac.
    case recordingMissing(fileName: String)
    case incompatibleFormat(receiver: Int, sender: Int)
    case invalidBundle(String)
    case recordingMismatch
    case noteImageMismatch
    /// The receiving Mac is recording, resuming or transcribing the meeting a replace targets.
    case meetingBusy(title: String, receiverName: String)

    public var errorDescription: String? {
        switch self {
        case .meetingNotFound:
            return "The meeting no longer exists."
        case .meetingNotSendable(let status):
            return "A meeting can be sent once it has finished (it is \(status))."
        case .recordingMissing(let fileName):
            return "The meeting's recording (\(fileName)) is missing from this Mac, so it can't be sent with its audio. Restore the file to send it."
        case .incompatibleFormat(let receiver, let sender):
            return "The sending Mac uses transfer format \(sender) and the receiving Mac reads format \(receiver). Update muesli so both Macs use the same transfer format."
        case .invalidBundle(let detail):
            return "The meeting could not be read: \(detail)"
        case .recordingMismatch:
            return "The recording did not arrive intact. Send the meeting again."
        case .noteImageMismatch:
            return "An image in the notes did not arrive intact. Send the meeting again."
        case .meetingBusy(let title, let receiverName):
            return "“\(title)” is busy on \(receiverName): it is recording or being transcribed there. Try again later."
        }
    }

    /// Stable machine-readable code for the CLI envelope the sender reads.
    public var code: String {
        switch self {
        case .meetingNotFound: return "meeting_not_found"
        case .meetingNotSendable: return "meeting_not_sendable"
        case .recordingMissing: return "recording_missing"
        case .incompatibleFormat: return "incompatible_format"
        case .invalidBundle: return "invalid_bundle"
        case .recordingMismatch: return "recording_mismatch"
        case .noteImageMismatch: return "note_image_mismatch"
        case .meetingBusy: return "meeting_busy"
        }
    }
}

public enum MeetingTransfer {
    /// Bump whenever the manifest's shape or meaning changes.
    /// 3: a participant's `person` is an opaque id of the sender's person, and every identifier
    /// but a calendar attendee's is an opaque id of its own source snapshot.
    /// 4: the note layout, the notes from before it, and the images the notes show.
    public static let formatVersion = 4
    public static let manifestFileName = "meeting.json"

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// Writes a bundle for one meeting into `directory` (created; must not already hold a bundle).
    /// The manifest is written last, so a directory with `meeting.json` is complete.
    @discardableResult
    public static func exportBundle(
        meetingID: Int64,
        from store: DictationStore,
        origin: MeetingTransferIdentity,
        appVersion: String,
        into directory: URL,
        now: Date = Date()
    ) throws -> MeetingTransferManifest {
        guard let snapshot = try store.meetingTransferSnapshot(id: meetingID) else {
            throw MeetingTransferError.meetingNotFound(meetingID)
        }
        guard snapshot.meeting.status != MeetingStatus.recording.rawValue,
              snapshot.meeting.status != MeetingStatus.processing.rawValue else {
            throw MeetingTransferError.meetingNotSendable(snapshot.meeting.status)
        }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var recording: MeetingTransferManifest.Recording?
        if let path = snapshot.savedRecordingPath, !path.isEmpty {
            // A meeting that has a recording is sent with it or not at all: an audio-less copy
            // would look complete on the other Mac.
            let source = URL(fileURLWithPath: path)
            guard fileManager.fileExists(atPath: path) else {
                throw MeetingTransferError.recordingMissing(fileName: source.lastPathComponent)
            }
            let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
            let fileName = "recording.\(ext)"
            let destination = directory.appendingPathComponent(fileName)
            try? fileManager.removeItem(at: destination)
            try fileManager.copyItem(at: source, to: destination)
            recording = .init(
                fileName: fileName,
                originalFileName: source.lastPathComponent,
                byteCount: try fileSize(destination),
                sha256: try sha256Hex(of: destination)
            )
        }

        let manifest = MeetingTransferManifest(
            formatVersion: formatVersion,
            appVersion: appVersion,
            origin: origin,
            sentAt: now,
            meeting: snapshot.meeting,
            folderPath: snapshot.folderPath,
            participants: portableParticipants(snapshot.participants),
            recording: recording,
            noteImages: try MeetingTransferNoteImages.export(
                shownIn: snapshot.meeting, from: store.resolvedDatabaseURL.deletingLastPathComponent(), into: directory
            )
        )
        try encoder().encode(manifest).write(to: directory.appendingPathComponent(manifestFileName), options: .atomic)
        return manifest
    }

    public static func readManifest(in directory: URL) throws -> MeetingTransferManifest {
        let url = directory.appendingPathComponent(manifestFileName)
        guard let data = try? Data(contentsOf: url) else {
            throw MeetingTransferError.invalidBundle("\(manifestFileName) is missing.")
        }
        // Check the version before decoding the rest, so a newer sender gets a version error
        // rather than a decoding error.
        struct Header: Decodable { let formatVersion: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else {
            throw MeetingTransferError.invalidBundle("\(manifestFileName) has no format version.")
        }
        guard header.formatVersion == formatVersion else {
            throw MeetingTransferError.incompatibleFormat(receiver: formatVersion, sender: header.formatVersion)
        }
        do {
            return try decoder().decode(MeetingTransferManifest.self, from: data)
        } catch {
            throw MeetingTransferError.invalidBundle(error.localizedDescription)
        }
    }

    /// The participants as they leave this Mac. A calendar attendee's identifier (`email:`,
    /// `calendar:`) means the same person on any Mac and travels as is. Every other identifier is
    /// local to this Mac (a Contacts identifier, a People identity picked for the meeting, a typed
    /// name, someone a summary found) and travels as an opaque id of that snapshot, so each source keeps its own row on
    /// the receiver and a re-send updates the same rows. `person` is an opaque id of this Mac's
    /// person, the same for every meeting sent, so the receiver groups the snapshots into one
    /// person of its own, here and across meetings. Person ids and Contacts identifiers never
    /// leave this Mac.
    static func portableParticipants(
        _ snapshots: [(participant: MeetingTransferManifest.Participant, personID: String?)]
    ) -> [MeetingTransferManifest.Participant] {
        snapshots.map { participant, personID in
            var copy = participant
            // A snapshot without a person (none after upstream's backfill) is a person of its own.
            copy.person = opaqueIdentifier(for: personID ?? participant.identifier)
            if !isPortableIdentifier(participant.identifier) {
                // `ocr:` marks someone a summary found: removing them must hold on the receiver
                // too, where the next summary would otherwise add them again.
                copy.identifier = (participant.identifier.hasPrefix("ocr:") ? "ocr:" : "")
                    + opaqueIdentifier(for: "source|" + participant.identifier)
            }
            return copy
        }
    }

    static func isPortableIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix("email:") || identifier.hasPrefix("calendar:")
    }

    static func opaqueIdentifier(for localValue: String) -> String {
        let digest = SHA256.hash(data: Data(localValue.utf8))
        return "sent:" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct MeetingTransferReceipt: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case created
        case updated
        /// The meeting is already here and the sender did not ask to replace it.
        case alreadyReceived = "already_received"
    }

    public var status: Status
    public var meetingID: Int64

    public init(status: Status, meetingID: Int64) {
        self.status = status
        self.meetingID = meetingID
    }
}

/// Imports bundles into this install. The duplicate check, the meeting, its people and the
/// origin mapping are one SQLite transaction (`BEGIN IMMEDIATE`), so concurrent receives are
/// serialized by the database and a crash leaves either all of a meeting or none of it.
public struct MeetingTransferReceiver {
    public let store: DictationStore
    public let supportDirectory: URL
    /// This Mac's name, as the sender is told when a meeting is busy here.
    public let name: String

    /// Test seams: run inside the transaction after every write and just before COMMIT, and
    /// after the commit, to stand in for a crash or a failure at that point.
    var beforeCommit: (() throws -> Void)?
    var afterCommit: (() throws -> Void)?

    public init(store: DictationStore, supportDirectory: URL, name: String) {
        self.store = store
        self.supportDirectory = supportDirectory
        self.name = name
    }

    private var recordingsDirectory: URL {
        supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
    }

    public func receive(bundleAt directory: URL, replaceExisting: Bool, now: Date = Date()) throws -> MeetingTransferReceipt {
        let manifest = try MeetingTransfer.readManifest(in: directory)
        let bundledRecording = try verifiedRecording(manifest.recording, in: directory)
        // Placed before the meeting: an image left behind by a failed import is unreferenced
        // and harmless, and the retry finds it in place.
        try MeetingTransferNoteImages.place(manifest.noteImages, from: directory, into: supportDirectory)
        let placedRecording = try bundledRecording.map { try placeRecording($0, original: manifest.recording!.originalFileName) }

        let outcome: DictationStore.MeetingTransferReceiveOutcome
        do {
            outcome = try store.receiveTransferredMeeting(
                manifest,
                savedRecordingPath: placedRecording?.path,
                replaceExisting: replaceExisting,
                receiverName: name,
                now: now,
                beforeCommit: beforeCommit
            )
        } catch {
            if let placedRecording { try? FileManager.default.removeItem(at: placedRecording) }
            throw error
        }

        switch outcome {
        case .alreadyReceived(let meetingID):
            if let placedRecording { try? FileManager.default.removeItem(at: placedRecording) }
            try afterCommit?()
            return MeetingTransferReceipt(status: .alreadyReceived, meetingID: meetingID)
        case .created(let meetingID):
            try afterCommit?()
            return MeetingTransferReceipt(status: .created, meetingID: meetingID)
        case .updated(let meetingID, let replacedRecordingPath):
            if let replacedRecordingPath, isOwnRecording(replacedRecordingPath) {
                try? FileManager.default.removeItem(atPath: replacedRecordingPath)
            }
            try afterCommit?()
            return MeetingTransferReceipt(status: .updated, meetingID: meetingID)
        }
    }

    /// Origin meeting ids from `originInstanceID` that are still present (not deleted) here.
    public func inventory(originInstanceID: String) throws -> [Int64] {
        try store.meetingTransferInventory(originInstanceID: originInstanceID)
    }

    private func verifiedRecording(_ recording: MeetingTransferManifest.Recording?, in directory: URL) throws -> URL? {
        guard let recording else { return nil }
        guard !recording.fileName.contains("/"), recording.fileName != "..", !recording.fileName.isEmpty else {
            throw MeetingTransferError.invalidBundle("the recording name is not a plain file name.")
        }
        let url = directory.appendingPathComponent(recording.fileName)
        guard FileManager.default.fileExists(atPath: url.path),
              try MeetingTransfer.fileSize(url) == recording.byteCount,
              try MeetingTransfer.sha256Hex(of: url) == recording.sha256 else {
            throw MeetingTransferError.recordingMismatch
        }
        return url
    }

    /// Copies the bundled recording into muesli's own recordings folder, under the
    /// sender's file name plus a short unique suffix, so Re-transcribe and Show Recording work.
    private func placeRecording(_ source: URL, original: String) throws -> URL {
        try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        let originalURL = URL(fileURLWithPath: original)
        let stem = Self.safeFileStem(originalURL.deletingPathExtension().lastPathComponent)
        let ext = source.pathExtension
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let destination = recordingsDirectory.appendingPathComponent("\(stem)_\(suffix)").appendingPathExtension(ext)
        // A copy, not a move: the bundle stays intact (an APFS clone on the same volume).
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func isOwnRecording(_ path: String) -> Bool {
        URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL.path
            == recordingsDirectory.standardizedFileURL.path
    }

    static func safeFileStem(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        let collapsed = mapped.split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        return collapsed.isEmpty ? "Received-meeting" : String(collapsed.prefix(80))
    }
}

extension MeetingTransfer {
    /// The app version a bundle and `transfer hello` carry, for display: the app's marketing
    /// version, plus its build number when that differs.
    public static func appVersion(ofBundleAt bundleURL: URL) -> String? {
        guard let info = NSDictionary(contentsOf: bundleURL.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return appVersion(info: info as? [String: Any] ?? [:])
    }

    public static func appVersion(info: [String: Any]) -> String? {
        guard let short = info["CFBundleShortVersionString"] as? String, !short.isEmpty else { return nil }
        if let build = info["CFBundleVersion"] as? String, !build.isEmpty, build != short {
            return "\(short) (\(build))"
        }
        return short
    }

    /// The Mac's computer name (System Settings › General › Sharing).
    public static func computerName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        return Host.current().localizedName ?? "Mac"
    }
}

/// Tells a running muesli that a meeting arrived. The receive runs in `muesli-cli` under ssh,
/// outside the app's login session, where a distributed notification may not reach the app;
/// a Darwin notification is system-wide.
public enum MeetingTransferNotifications {
    public static let meetingReceived = "com.muesli.meeting-transfer.received"

    public static func postMeetingReceived() {
        notify_post(meetingReceived)
        MuesliNotifications.postDataDidChange()
    }

    /// Calls `handler` on the main queue for every arrival; returns a token for `stopObserving`.
    public static func observeMeetingReceived(_ handler: @escaping @Sendable () -> Void) -> Int32? {
        var token: Int32 = 0
        let status = notify_register_dispatch(meetingReceived, &token, DispatchQueue.main) { _ in handler() }
        return status == NOTIFY_STATUS_OK ? token : nil
    }

    public static func stopObserving(_ token: Int32) {
        notify_cancel(token)
    }
}

/// Splits a send of some meetings to some remotes into one batch per remote, setting aside the
/// meetings the sender's record says that remote already holds, so each remote's replace
/// question is asked once and only about those.
public struct MeetingTransferSendBatch: Equatable, Sendable {
    public var remoteID: String
    public var newMeetingIDs: [Int64]
    public var alreadySentMeetingIDs: [Int64]

    public static func plan(
        meetingIDs: [Int64],
        remoteIDs: [String],
        sentRemotesByMeeting: [Int64: Set<String>]
    ) -> [MeetingTransferSendBatch] {
        var seen = Set<Int64>()
        let meetings = meetingIDs.filter { seen.insert($0).inserted }
        return remoteIDs.map { remoteID in
            let already = meetings.filter { sentRemotesByMeeting[$0]?.contains(remoteID) == true }
            return MeetingTransferSendBatch(
                remoteID: remoteID,
                newMeetingIDs: meetings.filter { !already.contains($0) },
                alreadySentMeetingIDs: already
            )
        }
    }
}
