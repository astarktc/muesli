import AVFoundation
import MuesliCore
import SwiftUI

/// The backfill of past meetings (voiceprints patch, S4): runs in the background with progress,
/// can be cancelled and picks up where it stopped (the store queues only meetings not yet
/// scanned, or whose scan failed), yields to a live recording (`SpeakerBackfillRunner`), then
/// holds the review list. Nothing is named until accepted here.
@MainActor
@Observable
final class MeetingSpeakerBackfillCenter {
    static let shared = MeetingSpeakerBackfillCenter()

    enum RunState: Equatable {
        case idle
        case running
        case cancelling
        case finished(cancelled: Bool)
    }

    private weak var controller: MuesliController?
    private(set) var runState: RunState = .idle
    private(set) var completed = 0
    private(set) var total = 0
    private(set) var currentFraction: Double = 0
    private(set) var remaining = 0
    private(set) var proposals: [SpeakerBackfillProposal] = []
    private(set) var me: SpeakerSelfPerson?
    private(set) var proposedMe: SpeakerSelfPerson?
    /// The proposals ticked for "Accept all checked".
    var checks = SpeakerBackfillChecks()
    var errorMessage: String?
    private var task: Task<Void, Never>?

    var isRunning: Bool { runState == .running || runState == .cancelling }

    func bind(_ controller: MuesliController) {
        if self.controller == nil { self.controller = controller }
    }

    func reload() async {
        guard let controller else { return }
        me = await controller.selfPerson()
        proposedMe = me == nil ? await controller.proposedSelfPerson() : nil
        if !isRunning { remaining = (try? await controller.speakerBackfillQueue().count) ?? 0 }
        do {
            let loaded = try await controller.speakerBackfillReview()
            checks.load(loaded)
            proposals = loaded
        } catch {
            errorMessage = "The review list couldn’t load. \(error.localizedDescription)"
        }
    }

    func start() {
        guard let controller, !isRunning else { return }
        runState = .running
        task = Task { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Identifying speakers in past meetings"
            )
            defer { ProcessInfo.processInfo.endActivity(activity) }
            var cancelled = false
            do {
                let queue = try await controller.speakerBackfillQueue()
                self?.total = queue.count
                self?.completed = 0
                let runner = SpeakerBackfillRunner(
                    isCapturing: { controller.isMeetingRecording() },
                    waitWhileCapturing: {
                        while controller.isMeetingRecording() { try await Task.sleep(for: .seconds(10)) }
                    },
                    scan: { meeting, progress in try await controller.backfillSpeakers(of: meeting, progress: progress) },
                    onProgress: { self?.currentFraction = $0 },
                    onMeetingDone: {
                        self?.completed += 1
                        self?.remaining = max(0, queue.count - (self?.completed ?? 0))
                        await self?.reload()
                    }
                )
                try await runner.run(queue)
            } catch is CancellationError {
                cancelled = true
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.runState = .finished(cancelled: cancelled)
            self?.task = nil
            await self?.reload()
        }
    }

    func cancel() {
        guard runState == .running else { return }
        runState = .cancelling
        task?.cancel()
    }

    func chooseMe(_ personID: String) {
        perform { try await $0.setSelfPerson(personID) }
    }

    /// Proposes again against the voices enrolled now: run after accepting one-on-ones.
    func matchAgain() {
        perform { try await $0.refreshSpeakerBackfillProposals() }
    }

    func accept(_ proposal: SpeakerBackfillProposal) {
        perform {
            try await $0.acceptMeetingSpeakerProposal(
                meetingID: proposal.meetingID, speakerKey: proposal.speakerKey, expecting: proposal.personID
            )
        }
    }

    func reject(_ proposal: SpeakerBackfillProposal) {
        perform {
            try await $0.rejectSpeakerBackfillProposal(
                meetingID: proposal.meetingID, speakerKey: proposal.speakerKey, expecting: proposal.personID
            )
        }
    }

    func undo(meetingID: Int64) {
        perform { try await $0.undoSpeakerBackfill(meetingID: meetingID) }
    }

    func acceptAllChecked() {
        let chosen = proposals.filter { checks.isChecked($0) }
        perform { controller in
            var failures = 0
            for proposal in chosen {
                do {
                    try await controller.acceptMeetingSpeakerProposal(
                        meetingID: proposal.meetingID, speakerKey: proposal.speakerKey, expecting: proposal.personID
                    )
                } catch {
                    failures += 1
                }
            }
            if failures > 0 {
                throw NSError(domain: "MuesliSpeakerBackfill", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(failures) of \(chosen.count) couldn’t be accepted (a name that makes no label, a meeting busy processing, or a proposal that changed). Review those again, or name them from the meeting’s Speakers list.",
                ])
            }
        }
    }

    private func perform(_ action: @escaping (MuesliController) async throws -> Void) {
        guard let controller else { return }
        Task {
            do {
                try await action(controller)
            } catch {
                errorMessage = error.localizedDescription
            }
            await reload()
        }
    }
}

/// The backfill's run over its queue, one meeting at a time, apart from the UI. It never
/// shares the diarizer with a live meeting: it waits while one records, and when one starts
/// mid-scan it stops that scan at the next window of the recording (the scan's progress
/// report; nothing is written for it) and scans the meeting again from the start once the
/// recording ends.
@MainActor
struct SpeakerBackfillRunner {
    /// A meeting is recording (or stopping) now.
    let isCapturing: @MainActor () -> Bool
    /// Returns once no meeting is recording.
    let waitWhileCapturing: @MainActor () async throws -> Void
    /// Scans one meeting, reporting its progress after each window of the recording.
    let scan: @MainActor (SpeakerBackfillMeeting, @escaping @Sendable (Double) async -> Void) async throws -> Void
    let onProgress: @MainActor (Double) -> Void
    let onMeetingDone: @MainActor () async -> Void

    func run(_ queue: [SpeakerBackfillMeeting]) async throws {
        for meeting in queue {
            while try await scanUnlessCaptureStarts(meeting) == .yielded {}
            await onMeetingDone()
        }
    }

    private enum Attempt { case finished, yielded }

    private final class Yield: @unchecked Sendable {
        private let lock = NSLock()
        private var yielded = false
        var value: Bool { lock.withLock { yielded } }
        func set() { lock.withLock { yielded = true } }
    }

    /// One scan of the meeting, once no meeting records; `yielded` when a recording started
    /// during it.
    private func scanUnlessCaptureStarts(_ meeting: SpeakerBackfillMeeting) async throws -> Attempt {
        if isCapturing() { try await waitWhileCapturing() }
        try Task.checkCancellation()
        onProgress(0)
        let yield = Yield()
        let isCapturing = isCapturing
        let onProgress = onProgress
        let scan = scan
        let attempt = Task { @MainActor in
            try await scan(meeting) { fraction in
                await onProgress(fraction)
                if await isCapturing() {
                    yield.set()
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
        } catch is CancellationError {
            if yield.value, !Task.isCancelled {
                fputs("[speakers] backfill: meeting \(meeting.meetingID) paused for a recording\n", stderr)
                return .yielded
            }
            throw CancellationError()
        } catch {
            // One meeting (deleted, or busy re-transcribing meanwhile) never stops the run; it
            // stays queued for the next one.
            fputs("[speakers] backfill: meeting \(meeting.meetingID) skipped\n", stderr)
        }
        return .finished
    }
}

/// Which pending proposals "Accept all checked" takes: the store's checked ones when first
/// shown, then Alex's choice for each. A choice is about the proposal Alex saw: when a reload
/// (Match again) proposes another person for the speaker, or moves the match from checked to
/// unchecked, the choice no longer holds and the proposal starts again from the store's.
struct SpeakerBackfillChecks: Equatable {
    private(set) var checked: Set<String> = []
    /// What each pending proposal proposed when last loaded: the person, and whether checked.
    private var seen: [String: Basis] = [:]

    private struct Basis: Equatable {
        let personID: String
        let isChecked: Bool
    }

    var count: Int { checked.count }
    var isEmpty: Bool { checked.isEmpty }

    func isChecked(_ proposal: SpeakerBackfillProposal) -> Bool {
        !proposal.isApplied && checked.contains(proposal.id)
    }

    mutating func set(_ proposal: SpeakerBackfillProposal, checked isChecked: Bool) {
        if isChecked, !proposal.isApplied { checked.insert(proposal.id) } else { checked.remove(proposal.id) }
    }

    /// Takes the review as loaded now.
    mutating func load(_ proposals: [SpeakerBackfillProposal]) {
        var loaded: [String: Basis] = [:]
        for proposal in proposals {
            let basis = Basis(personID: proposal.personID, isChecked: proposal.isChecked)
            let previous = seen[proposal.id]
            let holds = previous.map { $0.personID == basis.personID && !($0.isChecked && !basis.isChecked) } ?? false
            if proposal.isApplied || !holds { set(proposal, checked: proposal.isChecked) }
            if !proposal.isApplied { loaded[proposal.id] = basis }
        }
        seen = loaded
        checked.formIntersection(loaded.keys)
    }
}

/// Plays a few seconds of a speaker's voice from the saved recording.
@MainActor
final class VoiceSamplePlayer {
    static let shared = VoiceSamplePlayer()
    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    func play(path: String, sample: SpeakerVoiceSample) {
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path)) else { return }
        player.currentTime = max(0, min(sample.start, player.duration - 1))
        player.play()
        self.player = player
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(sample.seconds))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    func stop() {
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
    }
}

/// People → "Identify speakers in past meetings…".
struct SpeakerBackfillEntry: View {
    let controller: MuesliController
    @State private var isPresented = false

    var body: some View {
        HStack(spacing: MuesliTheme.spacing12) {
            Image(systemName: "person.wave.2").foregroundStyle(MuesliTheme.accentText)
            VStack(alignment: .leading, spacing: 2) {
                Text("Speaker voices").font(MuesliTheme.headline())
                Text("Name the speakers of past meetings from their saved recordings.")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
            }
            Spacer()
            Button("Identify speakers in past meetings…") { isPresented = true }
                .buttonStyle(.muesli(.secondary))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(MuesliTheme.backgroundRaised))
        .sheet(isPresented: $isPresented) {
            SpeakerBackfillSheet(controller: controller)
        }
    }
}

struct SpeakerBackfillSheet: View {
    let controller: MuesliController
    @Environment(\.dismiss) private var dismiss
    @State private var center = MeetingSpeakerBackfillCenter.shared
    @State private var choosingMe = false

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text("Identify speakers in past meetings").font(MuesliTheme.title3())
            meSection
            Divider()
            runSection
            Divider()
            reviewSection
            HStack {
                if let error = center.errorMessage {
                    Text(error).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.recording)
                        .onTapGesture { center.errorMessage = nil }
                }
                Spacer()
                Button("Close") { VoiceSamplePlayer.shared.stop(); dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(MuesliTheme.spacing16)
        .frame(width: 640, height: 620)
        .task {
            center.bind(controller)
            await center.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakersDidChange)) { _ in
            Task { await center.reload() }
        }
        .sheet(isPresented: $choosingMe) {
            SpeakerSelfPicker(controller: controller) { center.chooseMe($0) }
        }
    }

    @ViewBuilder
    private var meSection: some View {
        HStack {
            if let me = center.me {
                Text("You are \(me.displayName).").font(MuesliTheme.callout())
                Button("Change…") { choosingMe = true }.buttonStyle(.link)
            } else if let proposed = center.proposedMe {
                Text("Are you \(proposed.displayName)? (on \(proposed.meetingCount) invites)").font(MuesliTheme.callout())
                Button("Yes, that’s me") { center.chooseMe(proposed.personID) }
                Button("Choose…") { choosingMe = true }
            } else {
                Text("Choose which person in People is you.").font(MuesliTheme.callout())
                Button("Choose…") { choosingMe = true }
            }
            Spacer()
        }
        .controlSize(.small)
        Text("One-on-ones and your own voice are proposed from knowing who you are.")
            .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
    }

    @ViewBuilder
    private var runSection: some View {
        switch center.runState {
        case .running, .cancelling:
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: center.total == 0 ? 0
                    : (Double(center.completed) + center.currentFraction) / Double(center.total))
                HStack {
                    Text("Meeting \(min(center.completed + 1, center.total)) of \(center.total) · \(Int(center.currentFraction * 100))%")
                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                    Spacer()
                    Button(center.runState == .cancelling ? "Stopping…" : "Cancel") { center.cancel() }
                        .disabled(center.runState == .cancelling)
                        .controlSize(.small)
                }
                Text("Runs in the background: you can close this window. Start again later to pick up where it stopped.")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
            }
        case .idle, .finished:
            HStack {
                Text(center.remaining == 0
                     ? "Every past meeting with a saved recording has been scanned."
                     : "\(center.remaining) past meetings with a saved recording to scan for voices.")
                    .font(MuesliTheme.callout())
                Spacer()
                Button(center.runState == .finished(cancelled: true) ? "Resume" : "Start") { center.start() }
                    .disabled(center.remaining == 0)
                    .controlSize(.small)
            }
        }
    }

    private var pending: [SpeakerBackfillProposal] { center.proposals.filter { !$0.isApplied } }

    private func group(_ kinds: Set<SpeakerBackfillProposal.Kind>) -> [SpeakerBackfillProposal] {
        pending.filter { kinds.contains($0.kind) }
    }

    @ViewBuilder
    private var reviewSection: some View {
        HStack {
            Text("Review").font(MuesliTheme.headline())
            Spacer()
            Button("Match again") { center.matchAgain() }
                .help("Propose again against the voices enrolled now, after accepting one-on-ones.")
            Button("Accept all checked (\(center.checks.count))") { center.acceptAllChecked() }
                .disabled(center.checks.isEmpty)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.small)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                section("One-on-ones", group([.oneOnOne]))
                section("One-on-ones: possibly the same person", group([.oneOnOnePossiblySame]))
                section("Your voice", group([.ownVoice, .ownVoiceInRoom]))
                section("Voice matches", group([.voiceMatch]))
                appliedSection
                if center.proposals.isEmpty {
                    Text("Nothing to review yet.").font(MuesliTheme.callout()).foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ rows: [SpeakerBackfillProposal]) -> some View {
        if !rows.isEmpty {
            Text("\(title) (\(rows.count))").font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                .padding(.top, 6)
            ForEach(rows) { proposal in row(proposal) }
        }
    }

    private func row(_ proposal: SpeakerBackfillProposal) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Toggle("", isOn: Binding(
                get: { center.checks.isChecked(proposal) },
                set: { center.checks.set(proposal, checked: $0) }
            ))
            .labelsHidden()
            VStack(alignment: .leading, spacing: 1) {
                Text("\(proposal.label) → \(Self.target(proposal))").font(MuesliTheme.callout())
                Text(Self.detail(proposal)).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                    .lineLimit(1)
                if !proposal.hasVoice {
                    Text("no voice found in the recording; proposed from the invite")
                        .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                }
            }
            Spacer()
            playButton(proposal)
            Button("Accept") { center.accept(proposal) }
            Button("Reject") { center.reject(proposal) }
        }
        .controlSize(.small)
    }

    /// Plays the stretch the scan stored for this voice, and only that: no voice, no sample.
    @ViewBuilder
    private func playButton(_ proposal: SpeakerBackfillProposal) -> some View {
        if let path = proposal.recordingPath, let sample = proposal.sample, FileManager.default.fileExists(atPath: path) {
            Button { VoiceSamplePlayer.shared.play(path: path, sample: sample) } label: { Image(systemName: "play.circle") }
                .buttonStyle(.plain)
                .help("Play \(Int(sample.seconds.rounded())) s of this voice")
        }
    }

    @ViewBuilder
    private var appliedSection: some View {
        let applied = center.proposals.filter(\.isApplied)
        if !applied.isEmpty {
            let meetings = Dictionary(grouping: applied, by: \.meetingID)
                .sorted { ($0.value.first?.meetingStart ?? .distantPast) < ($1.value.first?.meetingStart ?? .distantPast) }
            Text("Applied (\(applied.count))").font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                .padding(.top, 6)
            ForEach(meetings, id: \.key) { meetingID, rows in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rows.map { "\($0.speakerKey) → \(Self.target($0))" }.joined(separator: ", "))
                            .font(MuesliTheme.callout()).lineLimit(1)
                        Text(Self.meetingLine(rows[0])).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                    }
                    Spacer()
                    Button("Undo") { center.undo(meetingID: meetingID) }
                }
                .controlSize(.small)
            }
        }
    }

    private static func target(_ proposal: SpeakerBackfillProposal) -> String {
        switch proposal.kind {
        case .ownVoice: return "your voice"
        case .ownVoiceInRoom: return "You"
        case .oneOnOne, .oneOnOnePossiblySame, .voiceMatch: return proposal.personName ?? "?"
        }
    }

    private static func meetingLine(_ proposal: SpeakerBackfillProposal) -> String {
        let date = proposal.meetingStart?.formatted(date: .abbreviated, time: .shortened) ?? ""
        return [date, proposal.meetingTitle].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func detail(_ proposal: SpeakerBackfillProposal) -> String {
        var parts = [meetingLine(proposal)]
        if let talk = MeetingSpeakersButton.talkTime(proposal.speechSeconds) { parts.append(talk) }
        if let score = proposal.score { parts.append(String(format: "match %.2f", score)) }
        if proposal.kind == .oneOnOne { parts.append("one-on-one invite") }
        if proposal.kind == .oneOnOnePossiblySame { parts.append("one-on-one invite · possibly the same person") }
        return parts.joined(separator: " · ")
    }
}

/// Chooses which person in People is you.
struct SpeakerSelfPicker: View {
    let controller: MuesliController
    let onChoose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var people: [MeetingParticipantDraft] = []

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text("Which person is you?").font(MuesliTheme.title3())
            TextField("Search people", text: $query).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(people, id: \.participantIdentifier) { person in
                        Button {
                            if let id = person.personID { onChoose(id) }
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(person.displayName).font(MuesliTheme.callout())
                                if let email = person.emailAddress {
                                    Text(email).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 260)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(MuesliTheme.spacing16)
        .frame(width: 380)
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            people = (try? await controller.globalSearchWorker.people(matching: query)) ?? []
        }
    }
}

/// On a person in People: "This is you", or a button to make them you (voiceprints patch).
struct SpeakerSelfBadge: View {
    let controller: MuesliController
    let personID: String
    @State private var isMe = false

    var body: some View {
        Group {
            if isMe {
                Label("This is you", systemImage: "person.fill.checkmark")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
            } else {
                Button("This is me") {
                    Task {
                        try? await controller.setSelfPerson(personID)
                        await load()
                    }
                }
                .buttonStyle(.muesli(.quiet))
                .help("Your voice turns in-room speakers into “You”, and you are never matched as a remote speaker.")
            }
        }
        .task(id: personID) { await load() }
    }

    private func load() async {
        isMe = await controller.selfPerson()?.personID == personID
    }
}
