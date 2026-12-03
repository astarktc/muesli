import AppKit
import Foundation
import MuesliCore
import Observation

/// "Send to…": copies finished meetings to muesli on other Macs over ssh. Holds the settings
/// (this Mac's name, the remotes), the cached record of what was sent where, the receiver's
/// "Sent from" names, and the background send queue with its progress.
@MainActor
@Observable
final class MeetingTransferCenter {
    static let shared = MeetingTransferCenter(
        store: DictationStore(databaseURL: MuesliPaths.defaultDatabaseURL(appName: AppIdentity.supportDirectoryName)),
        supportDirectory: AppIdentity.supportDirectoryURL,
        appVersion: MeetingTransfer.appVersion(info: Bundle.main.infoDictionary ?? [:]) ?? "unknown"
    )

    enum ConnectionState: Equatable {
        case testing
        case connected(MeetingTransferHello, warning: String?)
        case failed(String)
    }

    struct Job: Identifiable, Equatable {
        enum State: Equatable {
            case waiting
            case sending(Double)
            case sent
            /// The remote already had it and the send did not replace it.
            case alreadyThere
            case failed(String)

            var isFinished: Bool {
                switch self {
                case .waiting, .sending: return false
                case .sent, .alreadyThere, .failed: return true
                }
            }
        }

        let id = UUID()
        let meetingID: Int64
        let meetingTitle: String
        let remoteID: String
        let remoteName: String
        let replace: Bool
        var state: State = .waiting
    }

    /// One remote's replace question during a send.
    struct ReplaceQuestion: Identifiable, Equatable {
        let id = UUID()
        let remoteName: String
        let titles: [String]
    }

    enum ReplaceAnswer {
        case replace
        case skip
        case cancel
    }

    private struct PendingSend {
        var batches: [MeetingTransferSendBatch]
        var jobs: [Job] = []
    }

    private(set) var store: DictationStore
    private(set) var supportDirectory: URL
    let appVersion: String
    let computerName: String

    private(set) var settings = MeetingTransferSettings()
    private(set) var sentRemotesByMeeting: [Int64: Set<String>] = [:]
    private(set) var receivedOriginNames: [Int64: String] = [:]
    private(set) var connectionStates: [String: ConnectionState] = [:]
    private(set) var jobs: [Job] = []
    private(set) var lastError: String?
    /// Meetings waiting for the remote picker (two or more remotes configured).
    var pickerMeetingIDs: [Int64]?
    private(set) var replaceQuestion: ReplaceQuestion?

    @ObservationIgnored private var pendingSend: PendingSend?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var reconcileTimer: Timer?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private var receivedToken: Int32?
    @ObservationIgnored private var reconciling = Set<String>()
    @ObservationIgnored private var onDataChanged: (() -> Void)?
    @ObservationIgnored private var started = false

    init(store: DictationStore, supportDirectory: URL, appVersion: String, computerName: String = MeetingTransfer.computerName()) {
        self.store = store
        self.supportDirectory = supportDirectory
        self.appVersion = appVersion
        self.computerName = computerName
    }

    var identity: MeetingTransferIdentity { settings.identity(computerName: computerName) }
    var remotes: [MeetingTransferRemote] { settings.remotes }

    func remoteNames(holding meetingID: Int64) -> [String] {
        guard let ids = sentRemotesByMeeting[meetingID] else { return [] }
        return settings.remotes.filter { ids.contains($0.id) }.map(\.displayName)
    }

    /// The sender's name for a meeting received from another Mac.
    func originName(of meetingID: Int64) -> String? {
        receivedOriginNames[meetingID]
    }

    static func canSend(_ meeting: MeetingRecord) -> Bool {
        meeting.status != .recording && meeting.status != .processing
    }

    // MARK: - Lifecycle

    /// Loads state, reconciles with every remote, and keeps reconciling about daily (on an hourly
    /// check and whenever muesli becomes active). `onDataChanged` reloads the app's lists when a
    /// meeting arrives from another Mac.
    func start(store: DictationStore, onDataChanged: @escaping () -> Void) {
        guard !started else { return }
        started = true
        // The app's own database; its directory is the support directory the receiver uses too.
        self.store = store
        supportDirectory = store.resolvedDatabaseURL.deletingLastPathComponent()
        self.onDataChanged = onDataChanged
        reloadLocalState()
        receivedToken = MeetingTransferNotifications.observeMeetingReceived { [weak self] in
            Task { @MainActor in
                self?.reloadReceivedOrigins()
                self?.onDataChanged?()
            }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconcileIfDue() }
        }
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reconcileIfDue() }
        }
        reconcileIfDue(force: true)
    }

    func reloadLocalState() {
        do {
            settings = try MeetingTransferSettingsStore(supportDirectory: supportDirectory).load()
        } catch {
            lastError = "Couldn't read Send to settings: \(error.localizedDescription)"
        }
        reloadSentRecord()
        reloadReceivedOrigins()
    }

    private func reloadSentRecord() {
        sentRemotesByMeeting = (try? MeetingTransferSentLedger(supportDirectory: supportDirectory).snapshot().remotesByMeeting) ?? [:]
    }

    func reloadReceivedOrigins() {
        let origins = (try? store.meetingTransferOrigins()) ?? []
        receivedOriginNames = Dictionary(origins.map { ($0.localMeetingID, $0.originName) }, uniquingKeysWith: { _, last in last })
    }

    // MARK: - Settings

    func setDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSettings { $0.deviceName = trimmed.isEmpty || trimmed == self.computerName ? nil : trimmed }
    }

    /// Adds a remote and tests it; the remote's own name fills an empty name.
    @discardableResult
    func addRemote(name: String, destination: String) throws -> MeetingTransferRemote {
        let parsed = try MeetingTransferSSHDestination(parsing: destination)
        let remote = MeetingTransferRemote(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            destination: destination.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        _ = parsed
        updateSettings { $0.remotes.append(remote) }
        testConnection(remoteID: remote.id)
        return remote
    }

    func updateRemote(id: String, name: String, destination: String) throws {
        _ = try MeetingTransferSSHDestination(parsing: destination)
        let trimmedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        var destinationChanged = false
        updateSettings { settings in
            guard let index = settings.remotes.firstIndex(where: { $0.id == id }) else { return }
            destinationChanged = settings.remotes[index].destination != trimmedDestination
            settings.remotes[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            settings.remotes[index].destination = trimmedDestination
            if destinationChanged { settings.remotes[index].remoteInstanceID = nil }
        }
        if destinationChanged { testConnection(remoteID: id) }
    }

    func removeRemote(id: String) {
        updateSettings { $0.remotes.removeAll { $0.id == id } }
        connectionStates[id] = nil
        _ = try? MeetingTransferSentLedger(supportDirectory: supportDirectory).forget(remoteID: id)
        reloadSentRecord()
    }

    private func updateSettings(_ body: @escaping (inout MeetingTransferSettings) -> Void) {
        do {
            settings = try MeetingTransferSettingsStore(supportDirectory: supportDirectory).update(body)
            lastError = nil
        } catch {
            lastError = "Couldn't save Send to settings: \(error.localizedDescription)"
        }
    }

    func testConnection(remoteID: String) {
        guard let remote = remotes.first(where: { $0.id == remoteID }),
              let destination = try? MeetingTransferSSHDestination(parsing: remote.destination) else { return }
        connectionStates[remoteID] = .testing
        let ownInstanceID = settings.instanceID
        Task {
            do {
                let hello = try await MeetingTransferRemoteClient(destination: destination).hello()
                guard hello.instanceID != ownInstanceID else {
                    connectionStates[remoteID] = .failed("That is this Mac.")
                    return
                }
                updateSettings { settings in
                    guard let index = settings.remotes.firstIndex(where: { $0.id == remoteID }) else { return }
                    settings.remotes[index].remoteInstanceID = hello.instanceID
                    if settings.remotes[index].name.isEmpty { settings.remotes[index].name = hello.name }
                }
                // Only the transfer format has to match; different app versions send fine.
                var warning: String?
                if hello.formatVersion != MeetingTransfer.formatVersion {
                    warning = "It reads transfer format \(hello.formatVersion) and this Mac sends format \(MeetingTransfer.formatVersion). Update muesli so both Macs use the same transfer format."
                }
                connectionStates[remoteID] = .connected(hello, warning: warning)
            } catch {
                connectionStates[remoteID] = .failed(Self.message(for: error))
            }
        }
    }

    // MARK: - Sending

    /// Starts a send from the list or a meeting: straight to the only remote, or through the
    /// picker when there are several.
    func requestSend(meetingIDs: [Int64]) {
        let sendable = meetingIDs.filter { id in (try? store.meeting(id: id)).map(Self.canSend) ?? false }
        guard !sendable.isEmpty else { return }
        switch remotes.count {
        case 0:
            return
        case 1:
            send(meetingIDs: sendable, to: [remotes[0].id])
        default:
            pickerMeetingIDs = sendable
        }
    }

    /// Sends to the chosen remotes, asking per remote before replacing meetings it already has.
    func send(meetingIDs: [Int64], to remoteIDs: [String]) {
        pickerMeetingIDs = nil
        let batches = MeetingTransferSendBatch.plan(
            meetingIDs: meetingIDs,
            remoteIDs: remoteIDs.filter { id in remotes.contains { $0.id == id } },
            sentRemotesByMeeting: sentRemotesByMeeting
        )
        pendingSend = PendingSend(batches: batches)
        advancePendingSendAfterPresentation()
    }

    func answerReplaceQuestion(_ answer: ReplaceAnswer) {
        guard var pending = pendingSend, !pending.batches.isEmpty else { return }
        let batch = pending.batches.removeFirst()
        replaceQuestion = nil
        switch answer {
        case .replace:
            pending.jobs += makeJobs(batch.newMeetingIDs, remoteID: batch.remoteID, replace: false)
            pending.jobs += makeJobs(batch.alreadySentMeetingIDs, remoteID: batch.remoteID, replace: true)
        case .skip:
            pending.jobs += makeJobs(batch.newMeetingIDs, remoteID: batch.remoteID, replace: false)
        case .cancel:
            break
        }
        pendingSend = pending
        advancePendingSendAfterPresentation()
    }

    /// Lets a closing sheet or alert finish before the next replace question is presented.
    private func advancePendingSendAfterPresentation() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            self?.advancePendingSend()
        }
    }

    private func advancePendingSend() {
        guard var pending = pendingSend else { return }
        while let batch = pending.batches.first {
            if !batch.alreadySentMeetingIDs.isEmpty {
                pendingSend = pending
                let remoteName = remotes.first { $0.id == batch.remoteID }?.displayName ?? "the other Mac"
                replaceQuestion = ReplaceQuestion(remoteName: remoteName, titles: batch.alreadySentMeetingIDs.map(title(of:)))
                return
            }
            pending.batches.removeFirst()
            pending.jobs += makeJobs(batch.newMeetingIDs, remoteID: batch.remoteID, replace: false)
        }
        pendingSend = nil
        enqueue(pending.jobs)
    }

    private func makeJobs(_ meetingIDs: [Int64], remoteID: String, replace: Bool) -> [Job] {
        let remoteName = remotes.first { $0.id == remoteID }?.displayName ?? "the other Mac"
        return meetingIDs.map {
            Job(meetingID: $0, meetingTitle: title(of: $0), remoteID: remoteID, remoteName: remoteName, replace: replace)
        }
    }

    private func title(of meetingID: Int64) -> String {
        let title = (try? store.meeting(id: meetingID))?.title ?? ""
        return title.isEmpty ? "Untitled meeting" : title
    }

    private func enqueue(_ newJobs: [Job]) {
        guard !newJobs.isEmpty else { return }
        // Clear the previous round's results once a new send starts.
        if jobs.allSatisfy(\.state.isFinished) { jobs.removeAll() }
        let queued = Set(jobs.filter { !$0.state.isFinished }.map { "\($0.meetingID)|\($0.remoteID)" })
        jobs += newJobs.filter { !queued.contains("\($0.meetingID)|\($0.remoteID)") }
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.runQueue()
        }
    }

    private func runQueue() async {
        while let index = jobs.firstIndex(where: { $0.state == .waiting }) {
            let job = jobs[index]
            setState(.sending(0), for: job.id)
            setState(await perform(job), for: job.id)
        }
        worker = nil
        reloadSentRecord()
    }

    private func setState(_ state: Job.State, for jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].state = state
    }

    private func perform(_ job: Job) async -> Job.State {
        guard let remote = remotes.first(where: { $0.id == job.remoteID }) else {
            return .failed("\(job.remoteName) was removed from Settings.")
        }
        let store = self.store
        let identity = self.identity
        let appVersion = self.appVersion
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-send-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let destination = try MeetingTransferSSHDestination(parsing: remote.destination)
            _ = try await Task.detached(priority: .userInitiated) {
                try MeetingTransfer.exportBundle(
                    meetingID: job.meetingID, from: store, origin: identity, appVersion: appVersion, into: directory
                )
            }.value
            let jobID = job.id
            let receipt = try await MeetingTransferRemoteClient(destination: destination).send(
                bundle: directory,
                replaceExisting: job.replace
            ) { [weak self] fraction in
                Task { @MainActor in
                    guard let self, let index = self.jobs.firstIndex(where: { $0.id == jobID }),
                          case .sending = self.jobs[index].state else { return }
                    self.jobs[index].state = .sending(fraction)
                }
            }
            try MeetingTransferSentLedger(supportDirectory: supportDirectory)
                .recordSent(meetingID: job.meetingID, remoteID: job.remoteID, remoteMeetingID: receipt.meetingID)
            reloadSentRecord()
            return receipt.status == .alreadyReceived ? .alreadyThere : .sent
        } catch {
            return .failed(Self.message(for: error))
        }
    }

    /// Clears finished jobs from the activity banner.
    func dismissFinishedJobs() {
        jobs.removeAll { $0.state.isFinished }
    }

    // MARK: - Reconciling

    /// Asks each remote which of this Mac's meetings it still has, at most about daily per remote
    /// unless forced; an unreachable remote keeps its cached record until the next attempt.
    func reconcileIfDue(force: Bool = false) {
        let now = Date()
        let snapshot = (try? MeetingTransferSentLedger(supportDirectory: supportDirectory).snapshot()) ?? .init()
        let origin = settings.instanceID
        for remote in remotes where !reconciling.contains(remote.id) {
            guard force || MeetingTransferSentLedger.isReconcileDue(lastReconciledAt: snapshot.reconciledAt[remote.id], now: now),
                  let destination = try? MeetingTransferSSHDestination(parsing: remote.destination) else { continue }
            reconciling.insert(remote.id)
            let remoteID = remote.id
            let ledger = MeetingTransferSentLedger(supportDirectory: supportDirectory)
            Task {
                defer { reconciling.remove(remoteID) }
                // An unreachable remote throws here and keeps its cached record.
                guard (try? await ledger.reconcile(remoteID: remoteID, fetchingInventory: {
                    Set(try await MeetingTransferRemoteClient(destination: destination)
                        .inventory(originInstanceID: origin).originMeetingIDs)
                })) != nil else { return }
                reloadSentRecord()
            }
        }
    }

    // MARK: - Messages

    static func message(for error: Error) -> String {
        if let error = error as? MeetingTransferRemoteError {
            return [error.errorDescription, error.recoverySuggestion].compactMap { $0 }.joined(separator: " ")
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
