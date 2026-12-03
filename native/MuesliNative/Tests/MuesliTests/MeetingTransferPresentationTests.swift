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
        /// `list` is the Meetings list itself; the others open the meeting.
        case meetings, timeline, search, list
        var testDescription: String { rawValue }
        static let opensMeeting: [Route] = [.meetings, .timeline, .search]
    }

    struct Dashboard {
        let support: URL
        let window: NSWindow
        let host: NSView
        let center: MeetingTransferCenter
        let appState: AppState
        let meetingID: Int64
        let otherMeetingID: Int64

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

    /// A dashboard showing a synthetic meeting by `route` (or the list of two), with `remotes` other
    /// Macs configured (two by default) and the meeting already on the first.
    func makeDashboard(_ route: Route, remotes: Int = 2, appearance: NSAppearance.Name? = nil) async throws -> Dashboard {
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
        let otherMeetingID = try store.insertMeeting(
            title: "Design review", calendarEventID: nil, startTime: start.addingTimeInterval(-86_400),
            endTime: start.addingTimeInterval(-84_600), rawTranscript: "[14:13:20] You: Hello.",
            formattedNotes: "## Summary\nHello.", micAudioPath: nil, systemAudioPath: nil
        )
        try MeetingTransferSettingsStore(supportDirectory: support).update {
            $0.remotes = Array([
                MeetingTransferRemote(id: "office", name: "Office", destination: "office"),
                MeetingTransferRemote(id: "studio", name: "Studio", destination: "studio"),
            ].prefix(remotes))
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
        appState.meetingRows = [meeting, try #require(try store.meeting(id: otherMeetingID))]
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
        case .list:
            appState.selectedTab = .meetings
            appState.meetingsNavigationState = .browser
            appState.selectedMeetingID = nil
            appState.selectedMeetingRecord = nil
        }

        let host = NSHostingView(rootView: DashboardRootView(appState: appState, controller: controller, transferCenter: center))
        host.frame = NSRect(x: 0, y: 0, width: 1100, height: 790)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = host
        // A SwiftUI sheet attaches only to a window on screen; a transparent one stays out of sight.
        window.alphaValue = 0
        window.orderFrontRegardless()
        let dashboard = Dashboard(support: support, window: window, host: host, center: center, appState: appState,
                                  meetingID: meetingID, otherMeetingID: otherMeetingID)
        try await dashboard.settle()
        return dashboard
    }

    @Test("Send with several Macs opens the picker wherever the meeting is open", arguments: Route.opensMeeting)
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

    @Test("the replace question appears and resolves wherever the meeting is open", arguments: Route.opensMeeting)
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

    // MARK: Select mode

    /// SwiftUI's accessibility nodes implement these selectors without declaring the protocol.
    struct Node {
        let object: NSObject
        func value(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var label: String? { value("accessibilityLabel") as? String }
        var role: String? { value("accessibilityRole") as? String }
        var text: String? { value("accessibilityValue") as? String }
        var isChecked: Bool { (value("accessibilityValue") as? NSNumber)?.boolValue == true }
        func press() -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard object.responds(to: selector) else { return false }
            let method = unsafeBitCast(object.method(for: selector), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            return method(object, selector)
        }
    }

    /// SwiftUI builds its accessibility tree only for an assistive client; claim to be one.
    func withAccessibility<T>(_ body: () async throws -> T) async rethrows -> T {
        _ = NSApplication.shared
        let attribute = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(attribute)
        NSApp.accessibilitySetValue(true, forAttribute: attribute)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: attribute) }
        return try await body()
    }

    func nodes(_ dashboard: Dashboard) -> [Node] {
        dashboard.host.layoutSubtreeIfNeeded()
        func walk(_ any: Any) -> [Node] {
            guard let object = any as? NSObject else { return [] }
            let node = Node(object: object)
            return [node] + (node.value("accessibilityChildren") as? [Any] ?? []).flatMap(walk)
        }
        return walk(dashboard.host)
    }

    func button(_ label: String, in dashboard: Dashboard) -> Node? {
        nodes(dashboard).first { $0.role == NSAccessibility.Role.button.rawValue && $0.label == label }
    }

    func checkbox(_ label: String, in dashboard: Dashboard) -> Node? {
        nodes(dashboard).first { $0.role == NSAccessibility.Role.checkBox.rawValue && $0.label == label }
    }

    func shows(_ text: String, in dashboard: Dashboard) -> Bool {
        nodes(dashboard).contains { $0.text == text }
    }

    func press(_ node: Node?, in dashboard: Dashboard) async throws {
        #expect(try #require(node).press())
        try await dashboard.settle()
    }

    @Test("Select puts the meeting list in select mode: a click toggles a row's checkbox instead of opening it")
    func selectMode() async throws { try await withAccessibility {
        let dashboard = try await makeDashboard(.list)
        defer { dashboard.close() }
        #expect(checkbox("Quarterly planning", in: dashboard) == nil)
        #expect(button("Quarterly planning", in: dashboard) != nil)

        try await press(button("Select", in: dashboard), in: dashboard)
        #expect(button("Select", in: dashboard) == nil)
        #expect(button("Done", in: dashboard) != nil)
        #expect(button("Select All", in: dashboard) != nil)
        #expect(shows("0 meetings selected", in: dashboard))
        #expect(checkbox("Quarterly planning", in: dashboard)?.isChecked == false)

        try await press(checkbox("Quarterly planning", in: dashboard), in: dashboard)
        #expect(dashboard.appState.meetingsNavigationState == .browser, "a click in select mode must not open the meeting")
        #expect(shows("1 meeting selected", in: dashboard))
        #expect(checkbox("Quarterly planning", in: dashboard)?.isChecked == true)
        try await press(checkbox("Design review", in: dashboard), in: dashboard)
        #expect(shows("2 meetings selected", in: dashboard))
        try await press(checkbox("Quarterly planning", in: dashboard), in: dashboard)
        #expect(shows("1 meeting selected", in: dashboard))
        #expect(checkbox("Quarterly planning", in: dashboard)?.isChecked == false)

        try await press(button("Done", in: dashboard), in: dashboard)
        #expect(button("Done", in: dashboard) == nil)
        #expect(!shows("1 meeting selected", in: dashboard))
        #expect(checkbox("Design review", in: dashboard) == nil)
        #expect(button("Select", in: dashboard) != nil)

        // A list that empties while selecting (a filter, the last meeting moved) keeps its way out.
        try await press(button("Select", in: dashboard), in: dashboard)
        dashboard.appState.meetingRows = []
        try await dashboard.settle()
        try await press(button("Done", in: dashboard), in: dashboard)
        #expect(button("Done", in: dashboard) == nil)
        #expect(button("Select", in: dashboard) != nil)
    } }

    @Test("Select shows only once another Mac is configured")
    func selectNeedsARemote() async throws { try await withAccessibility {
        let without = try await makeDashboard(.list, remotes: 0)
        defer { without.close() }
        #expect(button("Select", in: without) == nil)
        let with = try await makeDashboard(.list, remotes: 1)
        defer { with.close() }
        #expect(button("Select", in: with) != nil)
    } }

    /// A visual-inspection helper, not a check: writes the list with its Select button and in
    /// select mode, light and dark, to the temporary directory (paths in the output) for a look.
    /// Runs only with MUESLI_RENDER_SNAPSHOTS=1.
    @Test("select mode renders in light and dark (snapshots for a look)",
          .enabled(if: ProcessInfo.processInfo.environment["MUESLI_RENDER_SNAPSHOTS"] == "1"),
          arguments: [NSAppearance.Name.aqua, .darkAqua])
    func selectModeRenders(appearance: NSAppearance.Name) async throws { try await withAccessibility {
        let dashboard = try await makeDashboard(.list, appearance: appearance)
        defer { dashboard.close() }
        func render(_ name: String) throws {
            let bounds = dashboard.host.bounds
            let bitmap = try #require(dashboard.host.bitmapImageRepForCachingDisplay(in: bounds))
            dashboard.host.cacheDisplay(in: bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("muesli-select-mode-\(name)-\(appearance.rawValue).png")
            try png.write(to: url)
            print("select mode rendering: \(url.path)")
        }
        try render("button")
        try await press(button("Select", in: dashboard), in: dashboard)
        try await press(checkbox("Quarterly planning", in: dashboard), in: dashboard)
        try render("selecting")
    } }
}
