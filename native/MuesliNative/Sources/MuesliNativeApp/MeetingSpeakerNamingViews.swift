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

    /// The speaker behind a bubble: the row whose lines carry the label (by line time when
    /// several share it).
    func speaker(forLabel label: String, timestamp: String?) -> MeetingSpeaker? {
        let sharing = speakers.filter { $0.label == label }
        if sharing.count > 1, let timestamp, let row = sharing.first(where: { $0.lineTimes.contains(timestamp) }) {
            return row
        }
        return sharing.first
    }

    /// A diarized label, or a label one of this meeting's speakers carries.
    func canName(label: String) -> Bool {
        MeetingSpeakerLabels.isDiarizedLabel(label) || speakers.contains { $0.label == label }
    }

    func name(label: String, timestamp: String?) {
        guard let meetingID else { return }
        target = MeetingSpeakerNamingTarget(meetingID: meetingID, label: label, timestamp: timestamp)
    }

    func unname(_ speaker: MeetingSpeaker) {
        perform { try await $0.unnameMeetingSpeaker(meetingID: speaker.meetingID, speakerKey: speaker.speakerKey) }
    }

    func askToForgetVoice(of speaker: MeetingSpeaker) {
        guard let personID = speaker.personID else { return }
        Task {
            let count = await controller.voiceprintCount(personID: personID)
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
    let timestamp: String?
    var id: String { "\(meetingID)|\(label)|\(timestamp ?? "")" }
}

/// Adds the naming menu to a transcript bubble whose speaker can be named.
struct MeetingSpeakerBubbleMenu: ViewModifier {
    let message: TranscriptChatMessage
    let model: MeetingSpeakerNamingModel?
    let isEnabled: Bool

    func body(content: Content) -> some View {
        if let model, isEnabled, let label = message.speaker, model.canName(label: label) {
            let speaker = model.speaker(forLabel: label, timestamp: message.timestamp)
            content.contextMenu {
                if let speaker, speaker.isNamed {
                    Button("Rename \(label)…") { model.name(label: label, timestamp: message.timestamp) }
                    Button("Unname \(label)") { model.unname(speaker) }
                    Divider()
                    Button("Forget \(speaker.personName ?? label)'s Voice…") { model.askToForgetVoice(of: speaker) }
                } else {
                    Button("Name \(label)…") { model.name(label: label, timestamp: message.timestamp) }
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
                .sheet(item: Binding(get: { model.target }, set: { model.target = $0 })) { target in
                    MeetingSpeakerNamingSheet(target: target, model: model)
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
                meetingID: target.meetingID, label: target.label, at: target.timestamp, person: person, nameLabel: label
            )
        }
        dismiss()
    }
}
