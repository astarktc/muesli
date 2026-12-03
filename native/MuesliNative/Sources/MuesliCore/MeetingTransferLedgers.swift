import Darwin
import Foundation

/// Send-to-Mac state lives in `<support dir>/meeting-transfer/`, in small JSON files of its own
/// rather than in muesli.db: settings (this install's id and name, the configured remotes),
/// the sender's record of what it sent where, and the receiver's map from origin meetings to
/// local ones. Every read-modify-write holds an exclusive lock on `.lock`, because the
/// receiver's `muesli-cli` writes while the app may be reading.
public enum MeetingTransferStorage {
    public static let directoryName = "meeting-transfer"

    public static func directory(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    static func withExclusiveLock<T>(in supportDirectory: URL, _ body: () throws -> T) throws -> T {
        let directory = directory(in: supportDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent(".lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: path])
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    static func read<T: Decodable>(_ type: T.Type, file: String, in supportDirectory: URL) throws -> T? {
        let url = directory(in: supportDirectory).appendingPathComponent(file)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try MeetingTransfer.decoder().decode(T.self, from: data)
    }

    static func write<T: Encodable>(_ value: T, file: String, in supportDirectory: URL) throws {
        let directory = directory(in: supportDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try MeetingTransfer.encoder().encode(value)
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
    }
}

/// The receiver's map from (origin install, origin meeting id) to the local meeting.
public struct MeetingTransferReceivedLedger {
    public struct Entry: Codable, Equatable, Sendable {
        public var originInstanceID: String
        public var originMeetingID: Int64
        public var originName: String
        public var localMeetingID: Int64
        /// The folder the meeting was filed in on arrival; a re-send refiles it only while it
        /// still sits there, so a move made on this Mac is kept.
        public var placedFolderID: Int64?
        /// The recording this install wrote for the meeting, replaced on a re-send.
        public var recordingPath: String?
        public var receivedAt: Date
        public var updatedAt: Date
    }

    private struct File: Codable {
        var version = 1
        var entries: [Entry] = []
    }

    static let fileName = "received.json"
    public let supportDirectory: URL

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
    }

    public func entries() throws -> [Entry] {
        try MeetingTransferStorage.withExclusiveLock(in: supportDirectory) {
            try MeetingTransferStorage.read(File.self, file: Self.fileName, in: supportDirectory)?.entries ?? []
        }
    }

    public func origin(ofLocalMeeting meetingID: Int64) throws -> Entry? {
        try entries().first { $0.localMeetingID == meetingID }
    }

    func withLockedEntries<T>(_ body: (inout [Entry]) throws -> T) throws -> T {
        try MeetingTransferStorage.withExclusiveLock(in: supportDirectory) {
            var file = try MeetingTransferStorage.read(File.self, file: Self.fileName, in: supportDirectory) ?? File()
            let before = file.entries
            let result = try body(&file.entries)
            if file.entries != before {
                try MeetingTransferStorage.write(file, file: Self.fileName, in: supportDirectory)
            }
            return result
        }
    }
}

/// Another muesli install this one can send to, reached over ssh.
public struct MeetingTransferRemote: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// An ssh destination: a Host alias from ~/.ssh/config, or user@host[:port].
    public var destination: String
    /// The remote install's id, learned when its connection is tested.
    public var remoteInstanceID: String?

    /// The name, or the ssh destination until the remote has a name.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? destination : trimmed
    }

    public init(id: String = UUID().uuidString, name: String, destination: String, remoteInstanceID: String? = nil) {
        self.id = id
        self.name = name
        self.destination = destination
        self.remoteInstanceID = remoteInstanceID
    }
}

public struct MeetingTransferSettings: Codable, Equatable, Sendable {
    /// Stable per install; the identity a receiver records, never the display name.
    public var instanceID: String
    /// What a receiver shows as the source; nil means this Mac's computer name.
    public var deviceName: String?
    public var remotes: [MeetingTransferRemote]

    public init(instanceID: String = UUID().uuidString, deviceName: String? = nil, remotes: [MeetingTransferRemote] = []) {
        self.instanceID = instanceID
        self.deviceName = deviceName
        self.remotes = remotes
    }

    public func identity(computerName: String) -> MeetingTransferIdentity {
        let custom = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return MeetingTransferIdentity(instanceID: instanceID, name: custom.isEmpty ? computerName : custom)
    }
}

public struct MeetingTransferSettingsStore {
    static let fileName = "settings.json"
    public let supportDirectory: URL

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
    }

    /// The saved settings; the first call creates and saves this install's id.
    public func load() throws -> MeetingTransferSettings {
        try update { _ in }
    }

    @discardableResult
    public func update(_ body: (inout MeetingTransferSettings) throws -> Void) throws -> MeetingTransferSettings {
        try MeetingTransferStorage.withExclusiveLock(in: supportDirectory) {
            let saved = try MeetingTransferStorage.read(MeetingTransferSettings.self, file: Self.fileName, in: supportDirectory)
            var settings = saved ?? MeetingTransferSettings()
            try body(&settings)
            if settings != saved {
                try MeetingTransferStorage.write(settings, file: Self.fileName, in: supportDirectory)
            }
            return settings
        }
    }
}

/// The sender's cached record of which remotes hold which of its meetings. It drives the list
/// indicator and the replace prompt without asking the remotes, and is corrected by reconciling
/// with each remote's inventory.
public struct MeetingTransferSentLedger {
    public struct Entry: Codable, Equatable, Sendable {
        public var meetingID: Int64
        public var remoteID: String
        public var remoteMeetingID: Int64?
        public var sentAt: Date

        public init(meetingID: Int64, remoteID: String, remoteMeetingID: Int64?, sentAt: Date) {
            self.meetingID = meetingID
            self.remoteID = remoteID
            self.remoteMeetingID = remoteMeetingID
            self.sentAt = sentAt
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public var version = 1
        public var entries: [Entry] = []
        public var reconciledAt: [String: Date] = [:]

        public init() {}

        /// Remote ids holding each meeting.
        public var remotesByMeeting: [Int64: Set<String>] {
            entries.reduce(into: [:]) { $0[$1.meetingID, default: []].insert($1.remoteID) }
        }
    }

    public static let reconcileInterval: TimeInterval = 24 * 60 * 60
    static let fileName = "sent.json"
    public let supportDirectory: URL

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
    }

    public func snapshot() throws -> Snapshot {
        try MeetingTransferStorage.withExclusiveLock(in: supportDirectory) { try read() }
    }

    @discardableResult
    public func recordSent(meetingID: Int64, remoteID: String, remoteMeetingID: Int64?, at date: Date = Date()) throws -> Snapshot {
        try modify { snapshot in
            snapshot.entries.removeAll { $0.meetingID == meetingID && $0.remoteID == remoteID }
            snapshot.entries.append(Entry(meetingID: meetingID, remoteID: remoteID, remoteMeetingID: remoteMeetingID, sentAt: date))
        }
    }

    /// Keeps, for `remoteID`, only the meetings the remote still has.
    @discardableResult
    public func reconcile(remoteID: String, presentMeetingIDs: Set<Int64>, at date: Date = Date()) throws -> Snapshot {
        try modify { snapshot in
            snapshot.entries.removeAll { $0.remoteID == remoteID && !presentMeetingIDs.contains($0.meetingID) }
            snapshot.reconciledAt[remoteID] = date
        }
    }

    /// Forgets a remote that was removed from settings.
    @discardableResult
    public func forget(remoteID: String) throws -> Snapshot {
        try modify { snapshot in
            snapshot.entries.removeAll { $0.remoteID == remoteID }
            snapshot.reconciledAt[remoteID] = nil
        }
    }

    public static func isReconcileDue(lastReconciledAt: Date?, now: Date) -> Bool {
        guard let lastReconciledAt else { return true }
        return now.timeIntervalSince(lastReconciledAt) >= reconcileInterval || now < lastReconciledAt
    }

    private func read() throws -> Snapshot {
        try MeetingTransferStorage.read(Snapshot.self, file: Self.fileName, in: supportDirectory) ?? Snapshot()
    }

    private func modify(_ body: (inout Snapshot) -> Void) throws -> Snapshot {
        try MeetingTransferStorage.withExclusiveLock(in: supportDirectory) {
            var snapshot = try read()
            body(&snapshot)
            try MeetingTransferStorage.write(snapshot, file: Self.fileName, in: supportDirectory)
            return snapshot
        }
    }
}
