import AppKit
import MuesliCore
import SwiftUI

// MARK: - Settings › Meetings › Send to Another Mac

struct MeetingTransferSettingsContent: View {
    let center: MeetingTransferCenter

    @State private var isAdding = false
    @State private var editingRemoteID: String?
    @State private var draftName = ""
    @State private var draftDestination = ""
    @State private var draftError: String?
    @State private var remoteToRemove: MeetingTransferRemote?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                label: "This Mac's name",
                description: "Other Macs show meetings from this one as “Sent from \(center.identity.name)”."
            ) {
                PastableTextField(
                    text: center.settings.deviceName ?? "",
                    placeholder: center.computerName,
                    commitsOnEndEditing: true,
                    onChange: { center.setDeviceName($0) }
                )
                .frame(height: 22)
            }

            ForEach(center.remotes) { remote in
                Divider().background(MuesliTheme.surfaceBorder)
                if editingRemoteID == remote.id {
                    remoteForm(title: "Edit Mac", confirmLabel: "Save") {
                        try center.updateRemote(id: remote.id, name: draftName, destination: draftDestination)
                    }
                } else {
                    remoteRow(remote)
                }
            }

            Divider().background(MuesliTheme.surfaceBorder)
            if isAdding {
                remoteForm(title: "Add a Mac", confirmLabel: "Add") {
                    try center.addRemote(name: draftName, destination: draftDestination)
                }
            } else {
                SettingsRow(
                    label: center.remotes.isEmpty ? "Send meetings to another Mac" : "",
                    description: center.remotes.isEmpty
                        ? "Copy a meeting's notes, transcript, people and recording to muesli on another Mac."
                        : nil,
                    controlWidth: nil
                ) {
                    Button {
                        beginEditing(nil)
                        isAdding = true
                    } label: {
                        Label("Add Mac…", systemImage: "plus")
                            .font(MuesliTheme.font(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                    }
                    .buttonStyle(.muesli(.secondary))
                }
            }

            SettingsNote("muesli connects with your own ssh setup (keys, agent and ~/.ssh/config) and never asks for a password. The other Mac needs Remote Login turned on and muesli in Applications.")
                .padding(.top, MuesliTheme.spacing8)

            if let error = center.lastError {
                SettingsNote(error, tone: .error)
                    .padding(.top, MuesliTheme.spacing4)
            }
        }
        .alert(
            "Remove \(remoteToRemove?.displayName ?? "this Mac")?",
            isPresented: Binding(get: { remoteToRemove != nil }, set: { if !$0 { remoteToRemove = nil } })
        ) {
            Button("Remove", role: .destructive) {
                if let remote = remoteToRemove { center.removeRemote(id: remote.id) }
                remoteToRemove = nil
            }
            Button("Cancel", role: .cancel) { remoteToRemove = nil }
        } message: {
            Text("Meetings already sent stay on that Mac. This Mac forgets which ones were sent there.")
        }
    }

    private func remoteRow(_ remote: MeetingTransferRemote) -> some View {
        HStack(alignment: .top, spacing: SettingsLayout.columnSpacing) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MuesliTheme.textSecondary)
                    Text(remote.displayName)
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textPrimary)
                }
                .frame(minHeight: SettingsLayout.firstLineHeight, alignment: .leading)
                if remote.displayName != remote.destination {
                    Text(remote.destination)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .textSelection(.enabled)
                }
                connectionStatus(remote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: MuesliTheme.spacing8) {
                smallButton("Test", systemImage: "bolt.horizontal") { center.testConnection(remoteID: remote.id) }
                    .disabled(center.connectionStates[remote.id] == .testing)
                smallButton("Edit", systemImage: nil) {
                    beginEditing(remote)
                    isAdding = false
                    editingRemoteID = remote.id
                }
                smallButton("Remove", systemImage: nil, role: .destructive) { remoteToRemove = remote }
            }
            .frame(minHeight: SettingsLayout.firstLineHeight)
        }
        .padding(.vertical, MuesliTheme.spacing8)
    }

    @ViewBuilder
    private func connectionStatus(_ remote: MeetingTransferRemote) -> some View {
        switch center.connectionStates[remote.id] {
        case .testing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                SettingsNote("Connecting…")
            }
        case let .connected(hello, warning):
            SettingsNote("Connected to “\(hello.name)” · muesli \(hello.appVersion)")
            if let warning { SettingsNote(warning, tone: .warning) }
        case let .failed(message):
            SettingsNote(message, tone: .error)
        case nil:
            EmptyView()
        }
    }

    private func remoteForm(title: String, confirmLabel: String, save: @escaping () throws -> Void) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            Text(title)
                .font(MuesliTheme.captionMedium())
                .foregroundStyle(MuesliTheme.textSecondary)
            SettingsRow(label: "ssh host", description: "A Host alias from ~/.ssh/config, or user@host, optionally with :port.") {
                PastableTextField(text: draftDestination, placeholder: "work-mac or alex@work-mac.local:22") {
                    draftDestination = $0
                    draftError = nil
                }
                .frame(height: 22)
            }
            SettingsRow(label: "Name", description: "Leave empty to use the name the other Mac gives itself.") {
                PastableTextField(text: draftName, placeholder: "Work Mac") { draftName = $0 }
                    .frame(height: 22)
            }
            if let draftError {
                SettingsNote(draftError, tone: .error)
            }
            HStack(spacing: MuesliTheme.spacing8) {
                Spacer()
                smallButton("Cancel", systemImage: nil) { endEditing() }
                Button {
                    do {
                        try save()
                        endEditing()
                    } catch {
                        draftError = MeetingTransferCenter.message(for: error)
                    }
                } label: {
                    Text(confirmLabel)
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                }
                .buttonStyle(.muesli(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(draftDestination.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.vertical, MuesliTheme.spacing8)
    }

    private func smallButton(_ title: String, systemImage: String?, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 10, weight: .semibold))
                }
                Text(title).lineLimit(1)
            }
            .font(MuesliTheme.font(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(height: 26)
        }
        .buttonStyle(.muesli(role == .destructive ? .destructive : .secondary))
    }

    private func beginEditing(_ remote: MeetingTransferRemote?) {
        draftName = remote?.name ?? ""
        draftDestination = remote?.destination ?? ""
        draftError = nil
    }

    private func endEditing() {
        isAdding = false
        editingRemoteID = nil
        draftError = nil
    }
}

// MARK: - Send actions

/// "Send to <Mac>" with one remote, "Send to…" with several, or a way into Settings with none.
/// For menus and context menus.
struct MeetingTransferMenuItems: View {
    let center: MeetingTransferCenter
    let meetingIDs: [Int64]
    let openSettings: () -> Void

    var body: some View {
        switch center.remotes.count {
        case 0:
            Button(action: openSettings) {
                Label("Send to Another Mac…", systemImage: "paperplane")
            }
        case 1:
            let remote = center.remotes[0]
            let again = !meetingIDs.isEmpty && meetingIDs.allSatisfy { center.sentRemotesByMeeting[$0]?.contains(remote.id) == true }
            Button {
                center.requestSend(meetingIDs: meetingIDs)
            } label: {
                Label(again ? "Send to \(remote.displayName) Again" : "Send to \(remote.displayName)", systemImage: "paperplane")
            }
            .disabled(meetingIDs.isEmpty)
        default:
            Button {
                center.requestSend(meetingIDs: meetingIDs)
            } label: {
                Label("Send to…", systemImage: "paperplane")
            }
            .disabled(meetingIDs.isEmpty)
        }
    }
}

/// The remote picker and the per-remote replace question. `DashboardRootView` attaches it once,
/// around every page a meeting can be opened from (Meetings, Timeline, Search), and is its only
/// owner.
struct MeetingTransferPrompts: ViewModifier {
    let center: MeetingTransferCenter

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { center.pickerMeetingIDs != nil },
                set: { if !$0 { center.pickerMeetingIDs = nil } }
            )) {
                if let meetingIDs = center.pickerMeetingIDs {
                    MeetingTransferRemotePicker(center: center, meetingIDs: meetingIDs)
                }
            }
            .alert(
                "Replace on \(center.replaceQuestion?.remoteName ?? "the other Mac")?",
                isPresented: Binding(get: { center.replaceQuestion != nil }, set: { _ in })
            ) {
                Button("Replace") { center.answerReplaceQuestion(.replace) }
                Button("Skip") { center.answerReplaceQuestion(.skip) }
                Button("Cancel", role: .cancel) { center.answerReplaceQuestion(.cancel) }
            } message: {
                Text(replaceMessage)
            }
    }

    private var replaceMessage: String {
        guard let question = center.replaceQuestion else { return "" }
        if question.titles.count == 1 {
            return "“\(question.titles[0])” is already on \(question.remoteName). Replace it with this Mac's copy? Skip sends only meetings it doesn't have yet."
        }
        let listed = question.titles.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
        let more = question.titles.count > 3 ? " and \(question.titles.count - 3) more" : ""
        return "\(question.titles.count) of these meetings are already on \(question.remoteName): \(listed)\(more). Replace them with this Mac's copies? Skip sends only meetings it doesn't have yet."
    }
}

struct MeetingTransferRemotePicker: View {
    let center: MeetingTransferCenter
    let meetingIDs: [Int64]
    @State private var chosen: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meetingIDs.count == 1 ? "Send meeting to" : "Send \(meetingIDs.count) meetings to")
                    .font(MuesliTheme.headline())
                    .foregroundStyle(MuesliTheme.textPrimary)
                Text("Choose one or more Macs.")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                ForEach(center.remotes) { remote in
                    Toggle(isOn: Binding(
                        get: { chosen.contains(remote.id) },
                        set: { if $0 { chosen.insert(remote.id) } else { chosen.remove(remote.id) } }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(remote.displayName)
                                .font(MuesliTheme.body())
                                .foregroundStyle(MuesliTheme.textPrimary)
                            if let note = holdingNote(remote) {
                                Text(note)
                                    .font(MuesliTheme.caption())
                                    .foregroundStyle(MuesliTheme.textSecondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            HStack {
                Spacer()
                Button { center.pickerMeetingIDs = nil } label: {
                    Text("Cancel").padding(.horizontal, 12).frame(height: 28)
                }
                .buttonStyle(.muesli(.secondary))
                .keyboardShortcut(.cancelAction)
                Button {
                    let ids = center.remotes.map(\.id).filter(chosen.contains)
                    center.send(meetingIDs: meetingIDs, to: ids)
                } label: {
                    Text("Send").padding(.horizontal, 12).frame(height: 28)
                }
                .buttonStyle(.muesli(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(MuesliTheme.spacing24)
        .frame(width: 380)
        .background(MuesliTheme.backgroundBase)
    }

    private func holdingNote(_ remote: MeetingTransferRemote) -> String? {
        let held = meetingIDs.filter { center.sentRemotesByMeeting[$0]?.contains(remote.id) == true }.count
        guard held > 0 else { return nil }
        return meetingIDs.count == 1 ? "Already has this meeting" : "Already has \(held) of \(meetingIDs.count)"
    }
}

// MARK: - Progress

/// Background send progress and results, shown at the bottom of the dashboard on every page.
struct MeetingTransferActivityBanner: View {
    let center: MeetingTransferCenter

    var body: some View {
        let jobs = center.jobs
        if !jobs.isEmpty {
            let active = jobs.first { if case .sending = $0.state { return true } else { return false } }
            let failures = jobs.filter { if case .failed = $0.state { return true } else { return false } }
            let finished = jobs.filter(\.state.isFinished).count
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                HStack(spacing: MuesliTheme.spacing12) {
                    Image(systemName: failures.isEmpty ? "paperplane" : "exclamationmark.triangle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(failures.isEmpty ? MuesliTheme.accentText : MuesliTheme.warningText)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline(active: active, finished: finished, total: jobs.count, failures: failures.count))
                            .font(MuesliTheme.callout())
                            .foregroundStyle(MuesliTheme.textPrimary)
                            .lineLimit(2)
                        if finished < jobs.count {
                            ProgressView(value: overallProgress(jobs))
                                .progressViewStyle(.linear)
                                .tint(MuesliTheme.accent)
                        }
                    }
                    Spacer(minLength: 0)
                    if finished == jobs.count {
                        Button("Dismiss") { center.dismissFinishedJobs() }
                            .buttonStyle(.muesli(.quiet))
                            .font(MuesliTheme.font(size: 12, weight: .medium))
                    }
                }
                ForEach(failures) { job in
                    if case let .failed(message) = job.state {
                        // Line-limited rather than fixed-size: the split view sizes the detail
                        // column at narrow widths, where unbounded wrapping explodes its height.
                        Text("“\(job.meetingTitle)” → \(job.remoteName): \(message)")
                            .font(MuesliTheme.captionMedium())
                            .foregroundStyle(MuesliTheme.destructiveText)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(message)
                    }
                }
            }
            .padding(MuesliTheme.spacing12)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
    }

    private func headline(active: MeetingTransferCenter.Job?, finished: Int, total: Int, failures: Int) -> String {
        if let active {
            let position = total > 1 ? " (\(finished + 1) of \(total))" : ""
            return "Sending “\(active.meetingTitle)” to \(active.remoteName)…\(position)"
        }
        if finished < total { return "Preparing to send…" }
        let already = center.jobs.filter { $0.state == .alreadyThere }.count
        let sent = total - failures - already
        var parts: [String] = []
        let remotes = Array(Set(center.jobs.map(\.remoteName))).sorted()
        if sent > 0 {
            parts.append("Sent \(sent == 1 ? "1 meeting" : "\(sent) meetings") to \(remotes.joined(separator: " and "))")
        }
        if already > 0 {
            parts.append("\(already == 1 ? "1 was" : "\(already) were") already there (send again to replace)")
        }
        if failures > 0 {
            parts.append("\(failures == 1 ? "1 meeting" : "\(failures) meetings") couldn't be sent")
        }
        return parts.joined(separator: ". ") + "."
    }

    private func overallProgress(_ jobs: [MeetingTransferCenter.Job]) -> Double {
        let total = jobs.reduce(0.0) { sum, job in
            switch job.state {
            case .waiting: return sum
            case let .sending(fraction): return sum + fraction
            case .sent, .alreadyThere, .failed: return sum + 1
            }
        }
        return total / Double(max(jobs.count, 1))
    }
}

// MARK: - Indicators

/// In the meeting list: which other Macs hold this meeting (from the cached sent record), and
/// which Mac sent it here, so both ends of a send show it at a glance.
struct MeetingTransferListBadges: View {
    let center: MeetingTransferCenter
    let meetingID: Int64

    var body: some View {
        let names = center.remoteNames(holding: meetingID)
        if let origin = center.originName(of: meetingID) {
            MeetingTransferListBadge(
                systemImage: "arrow.down.circle.fill",
                text: origin,
                help: "Sent from \(origin)"
            )
        }
        if !names.isEmpty {
            MeetingTransferListBadge(
                systemImage: "paperplane.fill",
                text: names.count == 1 ? names[0] : "\(names.count) Macs",
                help: "Sent to \(names.joined(separator: ", "))"
            )
        }
    }
}

private struct MeetingTransferListBadge: View {
    let systemImage: String
    let text: String
    let help: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9, weight: .semibold))
            Text(text)
                .font(MuesliTheme.font(size: 10, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(MuesliTheme.textSecondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(MuesliTheme.textSecondary.opacity(0.12))
        .clipShape(Capsule())
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(help)
    }
}

/// In a meeting received from another Mac: “Sent from <name>”.
struct MeetingTransferSourceLabel: View {
    let center: MeetingTransferCenter
    let meetingID: Int64
    var leadingSeparator = false

    var body: some View {
        if let name = center.originName(of: meetingID) {
            if leadingSeparator {
                Text("·")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            HStack(spacing: 5) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 10, weight: .medium))
                Text("Sent from \(name)")
                    .font(MuesliTheme.callout())
                    .lineLimit(1)
            }
            .foregroundStyle(MuesliTheme.textSecondary)
            .accessibilityElement(children: .combine)
        }
    }
}

extension MuesliController {
    /// Settings › Meetings, where "Send to Another Mac" is configured.
    func openMeetingTransferSettings() {
        appState.selectedSettingsPane = .meetings
        openHistoryWindow(tab: .settings)
    }
}

// MARK: - Multi-select in the meeting list

/// ⌘-click toggles a meeting in the send selection and ⇧-click extends it; a plain click still
/// opens the meeting. In select mode (the list header's Select button) each row shows a checkbox
/// and a plain click toggles it instead. The context menu sends the selection, or the clicked
/// meeting alone.
struct MeetingTransferRowSelection: ViewModifier {
    let center: MeetingTransferCenter
    let meetingID: Int64
    let orderedIDs: [Int64]
    @Binding var selection: Set<Int64>
    @Binding var anchor: Int64?
    var isSelecting = false
    /// The meeting's title, for the select-mode checkbox's accessibility label.
    var title = ""
    let openSettings: () -> Void

    func body(content: Content) -> some View {
        let isSelected = selection.contains(meetingID)
        HStack(spacing: MuesliTheme.spacing8) {
            if isSelecting {
                MeetingTransferCheckbox(isOn: isSelected)
                    .padding(.leading, MuesliTheme.spacing8)
            }
            content
                // The row's own buttons (open, folder, delete) stand aside while it is a checkbox.
                .allowsHitTesting(!isSelecting)
                .accessibilityHidden(isSelecting)
        }
        .overlay {
            if isSelecting {
                // The whole row is the checkbox: a click, Space or VoiceOver's press toggles it.
                Button(action: toggle) {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title.isEmpty ? "Meeting" : title)
                .accessibilityAddTraits(isSelected ? [.isToggle, .isSelected] : .isToggle)
            }
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .fill(MuesliTheme.accent.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                            .strokeBorder(MuesliTheme.accent.opacity(0.55), lineWidth: 1.5)
                    )
                    .allowsHitTesting(false)
            }
        }
        .highPriorityGesture(TapGesture().modifiers(.command).onEnded { toggle() })
        .highPriorityGesture(TapGesture().modifiers(.shift).onEnded {
            selection.formUnion(Self.range(from: anchor, to: meetingID, in: orderedIDs))
            anchor = anchor ?? meetingID
        })
        .contextMenu {
            MeetingTransferMenuItems(
                center: center,
                meetingIDs: isSelected ? orderedIDs.filter(selection.contains) : [meetingID],
                openSettings: openSettings
            )
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func toggle() {
        if selection.contains(meetingID) { selection.remove(meetingID) } else { selection.insert(meetingID) }
        anchor = meetingID
    }

    static func range(from anchor: Int64?, to target: Int64, in ordered: [Int64]) -> [Int64] {
        guard let anchor, let start = ordered.firstIndex(of: anchor), let end = ordered.firstIndex(of: target) else {
            return [target]
        }
        return Array(ordered[min(start, end)...max(start, end)])
    }
}

/// Select mode's checkbox, in the round style of Photos and Mail.
struct MeetingTransferCheckbox: View {
    let isOn: Bool

    var body: some View {
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 17, weight: .regular))
            .foregroundStyle(isOn ? MuesliTheme.accent : MuesliTheme.textTertiary)
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
    }
}

/// The meeting list header's way into select mode. Shown only once another Mac is configured.
struct MeetingTransferSelectButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 11, weight: .medium))
                Text("Select")
                    .font(MuesliTheme.font(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, MuesliTheme.spacing12)
            .padding(.vertical, 8)
        }
        .buttonStyle(.muesli(.secondary))
        .fixedSize()
        .help("Select meetings to send to another Mac")
    }
}

/// Shown above the meeting list in select mode and while meetings are selected for sending.
/// In select mode, Done leaves it; a ⌘/⇧-click selection is cleared with Clear.
struct MeetingTransferSelectionBar: View {
    let center: MeetingTransferCenter
    let orderedIDs: [Int64]
    @Binding var selection: Set<Int64>
    var isSelecting = false
    var onDone: () -> Void = {}
    let openSettings: () -> Void

    var body: some View {
        let selected = orderedIDs.filter(selection.contains)
        HStack(spacing: MuesliTheme.spacing12) {
            Text(selected.count == 1 ? "1 meeting selected" : "\(selected.count) meetings selected")
                .font(MuesliTheme.callout())
                .foregroundStyle(MuesliTheme.textPrimary)
            Spacer(minLength: 0)
            Button("Select All") { selection = Set(orderedIDs) }
                .buttonStyle(.muesli(.quiet))
                .font(MuesliTheme.font(size: 12, weight: .medium))
                .disabled(selected.count == orderedIDs.count)
            if isSelecting {
                Button("Done", action: onDone)
                    .buttonStyle(.muesli(.quiet))
                    .font(MuesliTheme.font(size: 12, weight: .medium))
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("Clear") { selection = [] }
                    .buttonStyle(.muesli(.quiet))
                    .font(MuesliTheme.font(size: 12, weight: .medium))
                    .keyboardShortcut(.cancelAction)
            }
            Button {
                if center.remotes.isEmpty { openSettings() } else { center.requestSend(meetingIDs: selected) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "paperplane")
                        .font(.system(size: 11, weight: .semibold))
                    Text(sendLabel)
                        .font(MuesliTheme.font(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 7)
            }
            .buttonStyle(.muesli(.primary))
            .fixedSize()
            .disabled(selected.isEmpty)
        }
        .padding(.horizontal, MuesliTheme.spacing12)
        .padding(.vertical, MuesliTheme.spacing8)
        .background(MuesliTheme.accentSubtle)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
    }

    private var sendLabel: String {
        switch center.remotes.count {
        case 0: return "Send to Another Mac…"
        case 1: return "Send to \(center.remotes[0].displayName)"
        default: return "Send to…"
        }
    }
}
