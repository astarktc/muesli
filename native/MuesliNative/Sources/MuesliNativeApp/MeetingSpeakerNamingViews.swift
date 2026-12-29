import MuesliCore
import SwiftUI

/// Speaker naming in the meeting transcript (our voiceprints patch): a bubble's context menu
/// names, renames or unnames its speaker, through a People picker.
@MainActor
@Observable
final class MeetingSpeakerNamingModel {
    let controller: MuesliController
    var meetingID: Int64?
    private(set) var speakers: [MeetingSpeaker] = []
    var target: MeetingSpeakerNamingTarget?
    /// "This is me" waiting for you to choose yourself in People first.
    var meTarget: MeetingSpeakerNamingTarget?
    /// The person whose voice "Forget voice" is asking about.
    var forgetTarget: (personID: String, name: String, count: Int)?
    var errorMessage: String?

    init(controller: MuesliController) {
        self.controller = controller
    }

    func reload() async {
        guard let meetingID else { speakers = []; return }
        let loaded = (try? await controller.meetingSpeakers(meetingID: meetingID)) ?? []
        if self.meetingID == meetingID { speakers = loaded }
    }

    /// The speaker behind a bubble: the row that owns its line (`MeetingSpeaker.owner`), never
    /// a guess between speakers that share a name.
    func speaker(forLabel label: String, line: MeetingSpeakerRewrite.LineRef?) -> MeetingSpeaker? {
        MeetingSpeaker.owner(ofLabel: label, line: line, among: speakers)
    }

    /// A diarized label, or a line one of this meeting's speakers owns.
    func canName(label: String, line: MeetingSpeakerRewrite.LineRef?) -> Bool {
        MeetingSpeakerLabels.isDiarizedLabel(label) || speaker(forLabel: label, line: line) != nil
    }

    func name(label: String, line: MeetingSpeakerRewrite.LineRef?) {
        guard let meetingID else { return }
        target = MeetingSpeakerNamingTarget(meetingID: meetingID, label: label, line: line)
    }

    /// Confirms an automatic name, or accepts a suggestion under the person's name label (the
    /// naming sheet opens when the name makes no label).
    func confirm(_ speaker: MeetingSpeaker) {
        if speaker.isProposal {
            Task {
                do {
                    try await controller.acceptMeetingSpeakerProposal(
                        meetingID: speaker.meetingID, speakerKey: speaker.speakerKey, expecting: speaker.personID
                    )
                } catch MeetingSpeakerNamingError.invalidName {
                    name(label: speaker.label, line: speaker.lineRefs.first)
                } catch {
                    errorMessage = error.localizedDescription
                }
                await reload()
            }
            return
        }
        perform {
            try await $0.confirmMeetingSpeaker(
                meetingID: speaker.meetingID, speakerKey: speaker.speakerKey, nameLabel: speaker.label, expecting: speaker.personID
            )
        }
    }

    /// "This is me": the speaker's lines read "You" and the voice becomes yours. Asks who you
    /// are first when no one is.
    func markAsMe(label: String, line: MeetingSpeakerRewrite.LineRef?) {
        guard let meetingID else { return }
        let target = MeetingSpeakerNamingTarget(meetingID: meetingID, label: label, line: line)
        Task {
            if await controller.selfPerson() == nil {
                meTarget = target
            } else {
                perform { try await $0.nameMeetingSpeakerAsMe(meetingID: target.meetingID, label: target.label, at: target.line) }
            }
        }
    }

    /// An in-room microphone speaker ("Local speaker N"): the only side "This is me" is offered on.
    static func isInRoom(_ label: String) -> Bool {
        MeetingSpeakerLabels.isDiarizedLabel(label) && MeetingSpeakerLabels.systemSpeakerNumber(label) == nil
    }

    func chooseMeThenMark(_ personID: String, target: MeetingSpeakerNamingTarget) {
        perform { controller in
            try await controller.setSelfPerson(personID)
            try await controller.nameMeetingSpeakerAsMe(meetingID: target.meetingID, label: target.label, at: target.line)
        }
    }

    func unname(_ speaker: MeetingSpeaker) {
        perform { try await $0.unnameMeetingSpeaker(meetingID: speaker.meetingID, speakerKey: speaker.speakerKey, expecting: speaker.personID) }
    }

    func revertSummaryName(_ speaker: MeetingSpeaker) {
        perform { try await $0.revertSummaryName(meetingID: speaker.meetingID, speakerKey: speaker.speakerKey, expecting: speaker.label) }
    }

    func askToForgetVoice(of speaker: MeetingSpeaker) {
        guard let personID = speaker.personID else { return }
        Task {
            let count = await controller.storedVoiceprintCount(personID: personID)
            forgetTarget = (personID, speaker.personName ?? speaker.label, count)
        }
    }

    func perform(_ action: @escaping (MuesliController) async throws -> Void) {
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

struct MeetingSpeakerNamingTarget: Identifiable, Equatable {
    let meetingID: Int64
    let label: String
    /// The line it was asked from, which tells speakers that share a name apart.
    let line: MeetingSpeakerRewrite.LineRef?
    var id: String { "\(meetingID)|\(label)|\(line.map { "\($0.timestamp)|\($0.digest)|\($0.occurrence)" } ?? "")" }
}

/// Adds the naming menu to a transcript bubble whose speaker can be named.
struct MeetingSpeakerBubbleMenu: ViewModifier {
    let message: TranscriptChatMessage
    /// The transcript line behind the message (`MeetingSpeakerRewrite.line(atMessage:in:)`).
    let line: MeetingSpeakerRewrite.LineRef?
    let model: MeetingSpeakerNamingModel?
    let isEnabled: Bool
    /// Upstream's summary gave the label its name.
    var isSummaryNamed = false

    func body(content: Content) -> some View {
        if let model, isEnabled, let label = message.speaker, model.canName(label: label, line: line) {
            let speaker = model.speaker(forLabel: label, line: line)
            content.contextMenu {
                if let speaker, speaker.assignment == .auto {
                    Button("Confirm \(label)") { model.confirm(speaker) }
                    Button("Undo Auto Name") { model.unname(speaker) }
                    Divider()
                    Button("Rename \(label)…") { model.name(label: label, line: line) }
                } else if let speaker, speaker.isNamed {
                    Button("Rename \(label)…") { model.name(label: label, line: line) }
                    Button("Unname \(label)") { model.unname(speaker) }
                    Divider()
                    Button("Forget \(speaker.personName ?? label)'s Voice…") { model.askToForgetVoice(of: speaker) }
                } else {
                    if let speaker, speaker.isProposal, let person = speaker.personName {
                        Button("This Is \(person)") { model.confirm(speaker) }
                        Button("Not \(person)") { model.unname(speaker) }
                        Divider()
                    }
                    Button("Name \(label)…") { model.name(label: label, line: line) }
                    if let speaker, isSummaryNamed { Button("Not \(label)") { model.revertSummaryName(speaker) } }
                    if MeetingSpeakerNamingModel.isInRoom(label) {
                        Button("This Is Me") { model.markAsMe(label: label, line: line) }
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if speaker?.assignment == .auto {
                    MeetingSpeakerAutoBadge()
                        .padding(4)
                        .help("Named automatically from the voice. Right-click to confirm or undo.")
                }
            }
        } else {
            content
        }
    }
}

/// Loads the meeting's speakers for the transcript and presents the naming sheet.
struct MeetingSpeakerNamingHost: ViewModifier {
    let model: MeetingSpeakerNamingModel?
    let meetingID: Int64?

    func body(content: Content) -> some View {
        if let model {
            content
                .task(id: meetingID) {
                    model.meetingID = meetingID
                    await model.reload()
                }
                .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakersDidChange)) { notification in
                    guard notification.object == nil || notification.object as? Int64 == meetingID else { return }
                    Task { await model.reload() }
                }
                // Upstream's rename and summary change labels under the speakers too.
                .onReceive(NotificationCenter.default.publisher(for: .meetingSpeakerAttributionsDidChange)) { notification in
                    guard notification.object == nil || notification.object as? Int64 == meetingID else { return }
                    Task { await model.reload() }
                }
                .sheet(item: Binding(get: { model.target }, set: { model.target = $0 })) { target in
                    MeetingSpeakerNamingSheet(target: target, model: model)
                }
                .sheet(item: Binding(get: { model.meTarget }, set: { model.meTarget = $0 })) { target in
                    SpeakerSelfPicker(controller: model.controller) { model.chooseMeThenMark($0, target: target) }
                }
                .confirmationDialog(
                    "Forget \(model.forgetTarget?.name ?? "this person")'s voice?",
                    isPresented: Binding(get: { model.forgetTarget != nil }, set: { if !$0 { model.forgetTarget = nil } }),
                    titleVisibility: .visible
                ) {
                    Button("Forget Voice", role: .destructive) {
                        guard let personID = model.forgetTarget?.personID else { return }
                        model.forgetTarget = nil
                        model.perform { try await $0.forgetVoice(personID: personID) }
                    }
                } message: {
                    Text(MeetingSpeakerNamingHost.forgetMessage(count: model.forgetTarget?.count ?? 0))
                }
                .alert("Couldn't Name Speaker", isPresented: Binding(
                    get: { model.errorMessage != nil },
                    set: { if !$0 { model.errorMessage = nil } }
                )) {
                    Button("OK", role: .cancel) { model.errorMessage = nil }
                } message: {
                    Text(model.errorMessage ?? "")
                }
        } else {
            content
        }
    }
}

extension MeetingSpeakerNamingHost {
    static func forgetMessage(count: Int) -> String {
        let voices = count == 1 ? "1 saved voice sample" : "\(count) saved voice samples"
        return "Deletes \(voices). Names already in transcripts stay; Muesli stops recognizing this voice until you name it again."
    }
}

/// "Name Speaker 2": the meeting's people first, then People search, then a new person; the
/// transcript shows the person under an editable name label.
struct MeetingSpeakerNamingSheet: View {
    let target: MeetingSpeakerNamingTarget
    let model: MeetingSpeakerNamingModel

    private enum Choice: Hashable {
        case person(id: String, name: String)
        case new(name: String)

        var displayName: String {
            switch self {
            case .person(_, let name), .new(let name): return name
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var attendees: [MeetingParticipantDraft] = []
    @State private var results: [MeetingParticipantDraft] = []
    @State private var choice: Choice?
    @State private var nameLabel = ""
    @State private var isSaving = false

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var filteredAttendees: [MeetingParticipantDraft] {
        guard !trimmedQuery.isEmpty else { return attendees }
        return attendees.filter { $0.displayName.localizedCaseInsensitiveContains(trimmedQuery) }
    }

    private var otherPeople: [MeetingParticipantDraft] {
        let attending = Set(attendees.compactMap(\.personID))
        return results.filter { !attending.contains($0.personID ?? "") }
    }

    private var labelIsValid: Bool { MeetingSpeakerLabels.isNameLabel(nameLabel) }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text("Name \(target.label)")
                .font(MuesliTheme.title3())
            TextField("Search people, or type a new name", text: $query)
                .textFieldStyle(.roundedBorder)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !filteredAttendees.isEmpty {
                        sectionHeader("In this meeting")
                        ForEach(filteredAttendees, id: \.participantIdentifier) { person in
                            row(.person(id: person.personID ?? person.participantIdentifier, name: person.displayName),
                                detail: person.emailAddress)
                        }
                    }
                    if !otherPeople.isEmpty {
                        sectionHeader("People")
                        ForEach(otherPeople, id: \.participantIdentifier) { person in
                            row(.person(id: person.personID ?? person.participantIdentifier, name: person.displayName),
                                detail: person.emailAddress)
                        }
                    }
                    if !trimmedQuery.isEmpty {
                        sectionHeader("New person")
                        row(.new(name: trimmedQuery), detail: nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 220)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Shown in the transcript as")
                        .font(MuesliTheme.callout())
                        .foregroundStyle(MuesliTheme.textSecondary)
                    TextField("Name", text: $nameLabel)
                        .textFieldStyle(.roundedBorder)
                }
                if choice != nil, !labelIsValid {
                    Text(MeetingSpeakerNamingError.invalidName.localizedDescription)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.recording)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Name") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice == nil || !labelIsValid || isSaving)
            }
        }
        .padding(MuesliTheme.spacing16)
        .frame(width: 420)
        .task {
            attendees = (try? await model.controller.meetingSpeakerPeople(meetingID: target.meetingID)) ?? []
        }
        .task(id: trimmedQuery) {
            guard !trimmedQuery.isEmpty else { results = []; return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            results = (try? await model.controller.globalSearchWorker.people(matching: trimmedQuery)) ?? []
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textTertiary)
            .padding(.top, MuesliTheme.spacing8)
    }

    private func row(_ option: Choice, detail: String?) -> some View {
        Button {
            choice = option
            nameLabel = MeetingSpeakerLabels.nameLabel(forDisplayName: option.displayName) ?? ""
        } label: {
            HStack(spacing: MuesliTheme.spacing8) {
                Image(systemName: option == choice ? "checkmark.circle.fill" : "person.crop.circle")
                    .foregroundStyle(option == choice ? MuesliTheme.accent : MuesliTheme.textTertiary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.displayName).font(MuesliTheme.callout())
                    if let detail, detail != option.displayName {
                        Text(detail).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(option == choice ? MuesliTheme.surfaceSelected : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func save() {
        guard let choice, labelIsValid else { return }
        let person: MeetingSpeakerPerson
        switch choice {
        case .person(let id, _): person = .existing(personID: id)
        case .new(let name): person = .new(displayName: name)
        }
        isSaving = true
        let target = target
        let label = nameLabel
        model.perform { controller in
            try await controller.nameMeetingSpeaker(
                meetingID: target.meetingID, label: target.label, at: target.line, person: person, nameLabel: label
            )
        }
        dismiss()
    }
}

/// Marks a speaker named automatically from their voice, until confirmed.
struct MeetingSpeakerAutoBadge: View {
    var body: some View {
        Text("auto")
            .font(MuesliTheme.font(size: 9, weight: .semibold))
            .foregroundStyle(MuesliTheme.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(MuesliTheme.accent.opacity(0.15))
            .clipShape(Capsule())
    }
}

/// The meeting's speakers, beside the transcript's copy button: talk time, automatic names
/// with Confirm and Undo, suggestions with Accept and Reject, and names with Unname and
/// Forget Voice. Hidden for a meeting without recorded speakers.
struct MeetingSpeakersButton: View {
    let meetingID: Int64
    let isEnabled: Bool
    @State private var model: MeetingSpeakerNamingModel
    @State private var isPresented = false

    init(meetingID: Int64, controller: MuesliController, isEnabled: Bool) {
        self.meetingID = meetingID
        self.isEnabled = isEnabled
        _model = State(initialValue: MeetingSpeakerNamingModel(controller: controller))
    }

    private var pending: Int {
        model.speakers.filter { $0.assignment == .auto || $0.isProposal }.count
    }

    var body: some View {
        Group {
            if !model.speakers.isEmpty, isEnabled {
                Button { isPresented.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "person.wave.2")
                        Text(model.speakers.count == 1 ? "1 speaker" : "\(model.speakers.count) speakers")
                        if pending > 0 {
                            Text("\(pending) to review")
                                .foregroundStyle(MuesliTheme.accent)
                        }
                    }
                    .font(MuesliTheme.font(size: 12, weight: .medium))
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.horizontal, MuesliTheme.spacing12)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isPresented, arrowEdge: .bottom) { list }
            }
        }
        .modifier(MeetingSpeakerNamingHost(model: model, meetingID: meetingID))
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text("Speakers").font(MuesliTheme.title3())
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    ForEach(model.speakers) { speaker in row(speaker) }
                }
            }
        }
        .padding(MuesliTheme.spacing16)
        .frame(width: 380, height: 260)
    }

    private func row(_ speaker: MeetingSpeaker) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(speaker.label).font(MuesliTheme.callout())
                    if speaker.assignment == .auto { MeetingSpeakerAutoBadge() }
                }
                Text(detail(speaker))
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            Spacer()
            switch speaker.assignment {
            case .auto:
                Button("Confirm") { model.confirm(speaker) }
                Button("Undo") { model.unname(speaker) }
            case .suggested, .backfill:
                Button("Accept") { model.confirm(speaker) }
                Button("Reject") { model.unname(speaker) }
            case .manual, .confirmed:
                Menu("Named") {
                    Button("Rename…") { isPresented = false; model.name(label: speaker.label, line: speaker.lineRefs.first) }
                    Button("Unname") { model.unname(speaker) }
                    Divider()
                    Button("Forget \(speaker.personName ?? speaker.label)'s Voice…") { model.askToForgetVoice(of: speaker) }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            case .rejected, nil:
                Button("Name…") { isPresented = false; model.name(label: speaker.label, line: speaker.lineRefs.first) }
                if MeetingSpeakerNamingModel.isInRoom(speaker.speakerKey) {
                    Button("This Is Me") { model.markAsMe(label: speaker.label, line: speaker.lineRefs.first) }
                }
            }
        }
        .controlSize(.small)
    }

    private func detail(_ speaker: MeetingSpeaker) -> String {
        var parts = [speaker.speakerKey == speaker.label ? nil : speaker.speakerKey,
                     Self.talkTime(speaker.speechSeconds)].compactMap { $0 }
        if speaker.isProposal, let person = speaker.personName {
            parts.append("sounds like \(person)")
        }
        if let score = speaker.score, speaker.assignment == .auto || speaker.isProposal {
            parts.append(String(format: "match %.2f", score))
        }
        if !speaker.hasVoice { parts.append("too little speech for a voice") }
        return parts.joined(separator: " · ")
    }

    static func talkTime(_ seconds: Double) -> String? {
        guard seconds > 0 else { return nil }
        let minutes = Int(seconds) / 60
        return minutes > 0 ? "\(minutes) min \(Int(seconds) % 60) s" : "\(Int(seconds)) s"
    }
}
