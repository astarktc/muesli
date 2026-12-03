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
/// format version and app version it was built with.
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
    }

    public struct Participant: Codable, Equatable, Sendable {
        public var identifier: String
        public var displayName: String
        public var emailAddress: String?
        public var insertionOrder: Int
        public var source: String
        public var isSuppressed: Bool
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
}

public enum MeetingTransferError: Error, LocalizedError, Equatable {
    case meetingNotFound(Int64)
    case meetingNotSendable(String)
    case incompatibleFormat(receiver: Int, sender: Int)
    case incompatibleAppVersion(receiver: String, sender: String)
    case invalidBundle(String)
    case recordingMismatch

    public var errorDescription: String? {
        switch self {
        case .meetingNotFound:
            return "The meeting no longer exists."
        case .meetingNotSendable(let status):
            return "A meeting can be sent once it has finished (it is \(status))."
        case .incompatibleFormat(let receiver, let sender):
            return "The sending Mac uses transfer format \(sender) and the receiving Mac reads format \(receiver). Install the same muesli version on both Macs."
        case .incompatibleAppVersion(let receiver, let sender):
            return "The sending Mac runs muesli \(sender) and the receiving Mac runs muesli \(receiver). Install the same version on both Macs."
        case .invalidBundle(let detail):
            return "The meeting could not be read: \(detail)"
        case .recordingMismatch:
            return "The recording did not arrive intact. Send the meeting again."
        }
    }

    /// Stable machine-readable code for the CLI envelope the sender reads.
    public var code: String {
        switch self {
        case .meetingNotFound: return "meeting_not_found"
        case .meetingNotSendable: return "meeting_not_sendable"
        case .incompatibleFormat, .incompatibleAppVersion: return "incompatible_version"
        case .invalidBundle: return "invalid_bundle"
        case .recordingMismatch: return "recording_mismatch"
        }
    }
}

public enum MeetingTransfer {
    /// Bump whenever the manifest's shape or meaning changes.
    public static let formatVersion = 1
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
        if let path = snapshot.savedRecordingPath, !path.isEmpty, fileManager.fileExists(atPath: path) {
            let source = URL(fileURLWithPath: path)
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
            participants: snapshot.participants.map(portableParticipant),
            recording: recording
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

    /// Contacts identifiers are local to the sending Mac and never leave it; such a person is
    /// carried as a name (and email) snapshot under an opaque identifier.
    static func portableParticipant(_ participant: MeetingTransferManifest.Participant) -> MeetingTransferManifest.Participant {
        guard participant.identifier.hasPrefix("contact:") else { return participant }
        var copy = participant
        let digest = SHA256.hash(data: Data(participant.identifier.utf8))
        copy.identifier = "sent:" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return copy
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

/// Imports bundles into this install. One receive at a time per install: the received ledger's
/// lock is held from the duplicate check to the ledger update, across processes.
public struct MeetingTransferReceiver {
    public let store: DictationStore
    public let supportDirectory: URL
    public let appVersion: String

    public init(store: DictationStore, supportDirectory: URL, appVersion: String) {
        self.store = store
        self.supportDirectory = supportDirectory
        self.appVersion = appVersion
    }

    private var recordingsDirectory: URL {
        supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
    }

    public func receive(bundleAt directory: URL, replaceExisting: Bool, now: Date = Date()) throws -> MeetingTransferReceipt {
        let manifest = try MeetingTransfer.readManifest(in: directory)
        guard manifest.appVersion == appVersion else {
            throw MeetingTransferError.incompatibleAppVersion(receiver: appVersion, sender: manifest.appVersion)
        }
        let bundledRecording = try verifiedRecording(manifest.recording, in: directory)

        let ledger = MeetingTransferReceivedLedger(supportDirectory: supportDirectory)
        return try ledger.withLockedEntries { entries in
            let index = entries.firstIndex {
                $0.originInstanceID == manifest.origin.instanceID && $0.originMeetingID == manifest.meeting.originMeetingID
            }
            var existing: MeetingTransferReceivedLedger.Entry?
            if let index, try store.meetingTransferTargetExists(id: entries[index].localMeetingID) {
                existing = entries[index]
            }
            if let existing, !replaceExisting {
                return MeetingTransferReceipt(status: .alreadyReceived, meetingID: existing.localMeetingID)
            }

            let recordingPath = try bundledRecording.map { try placeRecording($0, original: manifest.recording!.originalFileName) }
            let result: (meetingID: Int64, folderID: Int64?)
            do {
                result = try store.applyTransferredMeeting(
                    manifest,
                    savedRecordingPath: recordingPath?.path,
                    replacing: existing.map { .init(meetingID: $0.localMeetingID, placedFolderID: $0.placedFolderID) }
                )
            } catch {
                if let recordingPath { try? FileManager.default.removeItem(at: recordingPath) }
                throw error
            }

            let entry = MeetingTransferReceivedLedger.Entry(
                originInstanceID: manifest.origin.instanceID,
                originMeetingID: manifest.meeting.originMeetingID,
                originName: manifest.origin.name,
                localMeetingID: result.meetingID,
                placedFolderID: result.folderID,
                recordingPath: recordingPath?.path,
                receivedAt: existing?.receivedAt ?? now,
                updatedAt: now
            )
            if let index { entries[index] = entry } else { entries.append(entry) }

            if let oldPath = existing?.recordingPath, oldPath != recordingPath?.path, isOwnRecording(oldPath) {
                try? FileManager.default.removeItem(atPath: oldPath)
            }
            return MeetingTransferReceipt(status: existing == nil ? .created : .updated, meetingID: result.meetingID)
        }
    }

    /// Origin meeting ids from `originInstanceID` that are still present (not deleted) here.
    public func inventory(originInstanceID: String) throws -> [Int64] {
        let entries = try MeetingTransferReceivedLedger(supportDirectory: supportDirectory).entries()
        return try entries
            .filter { $0.originInstanceID == originInstanceID }
            .filter { try store.meetingTransferTargetExists(id: $0.localMeetingID) }
            .map(\.originMeetingID)
            .sorted()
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
    /// The version a bundle carries and a receiver compares: the app's marketing version, plus
    /// its build number when that differs.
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
