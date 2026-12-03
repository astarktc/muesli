import AppKit
import Foundation
import MuesliCore
import SwiftUI
import Testing
import TelemetryDeck
@testable import MuesliNativeApp

/// Send to's picker and replace question are presented by the dashboard, so they appear wherever
/// a meeting is open: from the Meetings list, from Timeline and from Search.
@MainActor
@Suite("Meeting transfer presentation", .serialized)
struct MeetingTransferPresentationTests {
    enum Route: String, CaseIterable, CustomTestStringConvertible {
        case meetings, timeline, search
        var testDescription: String { rawValue }
    }

    struct Dashboard {
        let support: URL
        let window: NSWindow
        let host: NSView
        let center: MeetingTransferCenter
        let meetingID: Int64

        func settle() async throws {
            for _ in 0..<10 {
                await Task.yield()
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        /// Waits up to about two seconds for the window's sheet (SwiftUI sheets and alerts are
        /// window sheets on macOS) to appear or go away.
        func waitForSheet(_ present: Bool) async throws -> NSWindow? {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if (window.attachedSheet != nil) == present { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            return window.attachedSheet
        }

        func close() {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: support)
        }
    }

    /// A dashboard showing one synthetic meeting by `route`, with two other Macs configured and
    /// the meeting already on the first.
    func makeDashboard(_ route: Route) async throws -> Dashboard {
        let telemetry = TelemetryDeck.Config(appID: "00000000-0000-0000-0000-000000000000")
        telemetry.analyticsDisabled = true
        TelemetryDeck.initialize(config: telemetry)
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-transfer-ui-\(UUID().uuidString)", isDirectory: true)
        let store = DictationStore(databaseURL: support.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let meetingID = try store.insertMeeting(
            title: "Quarterly planning", calendarEventID: nil, startTime: start, endTime: start.addingTimeInterval(1_800),
            rawTranscript: "[14:13:20] You: Hi.", formattedNotes: "## Summary\nHi.", micAudioPath: nil, systemAudioPath: nil
        )
        try MeetingTransferSettingsStore(supportDirectory: support).update {
            $0.remotes = [
                MeetingTransferRemote(id: "office", name: "Office", destination: "office"),
                MeetingTransferRemote(id: "studio", name: "Studio", destination: "studio"),
            ]
        }
        try MeetingTransferSentLedger(supportDirectory: support).recordSent(meetingID: meetingID, remoteID: "office", remoteMeetingID: 7)
        let center = MeetingTransferCenter(store: store, supportDirectory: support, appVersion: "test", computerName: "Test Mac")
        center.reloadLocalState()

        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: .temporaryDirectory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: makeTestConfigStore(supportDirectory: support)
        )
        let appState = controller.appState
        let meeting = try #require(try store.meeting(id: meetingID))
        appState.selectedMeetingID = meetingID
        appState.selectedMeetingRecord = meeting
        appState.meetingsNavigationState = .document(meetingID)
        switch route {
        case .meetings:
            appState.selectedTab = .meetings
            appState.meetingDetailReturnDestination = .meetings
        case .timeline:
            appState.selectedTab = .timeline
            appState.meetingDetailReturnDestination = .timeline
        case .search:
            appState.selectedTab = .timeline
            appState.searchQuery = "planning"
        }

        let host = NSHostingView(rootView: DashboardRootView(appState: appState, controller: controller, transferCenter: center))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 790)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // A SwiftUI sheet attaches only to a window on screen; a transparent one stays out of sight.
        window.alphaValue = 0
        window.orderFrontRegardless()
        let dashboard = Dashboard(support: support, window: window, host: host, center: center, meetingID: meetingID)
        try await dashboard.settle()
        return dashboard
    }

    @Test("Send with several Macs opens the picker wherever the meeting is open", arguments: Route.allCases)
    func pickerAppears(route: Route) async throws {
        let dashboard = try await makeDashboard(route)
        defer { dashboard.close() }
        #expect(try await dashboard.waitForSheet(false) == nil)

        dashboard.center.requestSend(meetingIDs: [dashboard.meetingID])

        #expect(dashboard.center.pickerMeetingIDs == [dashboard.meetingID])
        #expect(try await dashboard.waitForSheet(true) != nil)
        dashboard.center.pickerMeetingIDs = nil
        #expect(try await dashboard.waitForSheet(false) == nil)
    }

    @Test("the replace question appears and resolves wherever the meeting is open", arguments: Route.allCases)
    func replaceQuestionAppearsAndResolves(route: Route) async throws {
        let dashboard = try await makeDashboard(route)
        defer { dashboard.close() }

        dashboard.center.send(meetingIDs: [dashboard.meetingID], to: ["office"])

        let sheet = try #require(try await dashboard.waitForSheet(true))
        #expect(dashboard.center.replaceQuestion?.remoteName == "Office")
        func buttons(in view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
        }
        let content = try #require(sheet.contentView)
        let cancel = try #require(buttons(in: content).first { $0.title == "Cancel" })
        cancel.performClick(nil)
        #expect(try await dashboard.waitForSheet(false) == nil)
        #expect(dashboard.center.replaceQuestion == nil)
        #expect(dashboard.center.jobs.isEmpty)
    }
}
