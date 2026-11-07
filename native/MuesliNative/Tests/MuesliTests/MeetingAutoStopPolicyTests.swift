import Foundation
import Testing
@testable import MuesliNativeApp

@MainActor
private final class MeetingAutoStopObserverHarness {
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var assertion: Bool? = true
    var eligible = true
    var stopCount = 0
    var observedCount = 0
    var acceptStop = true
    private var pollContinuation: CheckedContinuation<Void, Never>?
    private var probeContinuation: CheckedContinuation<Bool, Never>?
    var waitingForPoll: Bool { pollContinuation != nil }
    var waitingForProbe: Bool { probeContinuation != nil }

    func makeObserver() -> MeetingAutoStopObserver {
        MeetingAutoStopObserver(
            readAssertion: { [self] _ in assertion },
            probeConnectivity: { [self] in
                await withCheckedContinuation { probeContinuation = $0 }
            },
            now: { [self] in clock },
            waitForNextPoll: { [self] in
                await withCheckedContinuation { pollContinuation = $0 }
            },
            monitorNetwork: false
        )
    }

    func start(_ observer: MeetingAutoStopObserver) {
        observer.start(target: .zoom, isEligible: { [self] in eligible }, onAssertionObserved: { [self] in
            observedCount += 1
        }, onStop: { [self] in
            stopCount += 1
            return acceptStop
        })
        observer.observeNetwork(.available)
    }

    func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<10_000 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    func advancePoll() {
        let continuation = pollContinuation
        pollContinuation = nil
        continuation?.resume()
    }

    func finishProbe(_ reachable: Bool) {
        let continuation = probeContinuation
        probeContinuation = nil
        continuation?.resume(returning: reachable)
    }

    func finish(_ observer: MeetingAutoStopObserver) {
        observer.stop()
        advancePoll()
        finishProbe(false)
    }
}

@Suite("Meeting auto-stop policy")
struct MeetingAutoStopPolicyTests {
    @Test("assertion recovery while the connectivity probe is pending does not stop")
    @MainActor func assertionRecoveryDuringProbe() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.assertion = true
        harness.clock = harness.clock.addingTimeInterval(30)
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(harness.stopCount == 0)
        #expect(observer.hasObservedAssertion)
        harness.finish(observer)
    }

    @Test("pause during a pending probe discards the result and requires a fresh assertion")
    @MainActor func pauseDuringProbe() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.eligible = false
        observer.resetObservation()
        harness.clock = harness.clock.addingTimeInterval(40)
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.eligible = true
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(!observer.hasObservedAssertion)
        #expect(harness.stopCount == 0)
        harness.finish(observer)
    }

    @Test("cancellation while a connectivity probe is pending cannot stop a recording")
    @MainActor func cancellationDuringProbe() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        observer.stop()
        harness.clock = harness.clock.addingTimeInterval(40)
        harness.finishProbe(true)
        for _ in 0..<20 { await Task.yield() }
        #expect(harness.stopCount == 0)
        #expect(!observer.hasObservedAssertion)
    }

    @Test("confirmed assertion loss stops only once after the online grace")
    @MainActor func stopOnlyOnce() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(15)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.stopCount == 1 })
        for _ in 0..<20 { await Task.yield() }
        #expect(harness.stopCount == 1)
        harness.finish(observer)
    }

    @Test("wake invalidates a pending probe and the observer continues monitoring")
    @MainActor func wakeDuringProbe() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        observer.resetObservation(preservingNetwork: false)
        observer.observeNetwork(.available)
        harness.assertion = true
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(observer.hasObservedAssertion)
        #expect(harness.stopCount == 0)
        harness.finish(observer)
    }

    @Test("the observer reports its first sight of the call's assertion once per observation")
    @MainActor func reportsFirstObservedAssertion() async {
        let harness = MeetingAutoStopObserverHarness()
        harness.assertion = nil
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(harness.observedCount == 0)
        harness.assertion = true
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll && harness.observedCount == 1 })
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(harness.observedCount == 1)
        // A pause or a wake requires a fresh assertion, whose first sight is reported again.
        observer.resetObservation()
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll && harness.observedCount == 2 })
        harness.finish(observer)
    }

    @Test("a declined stop requires a fresh full loss grace before retrying")
    @MainActor func declinedStopRetriesAfterFreshGrace() async {
        let harness = MeetingAutoStopObserverHarness()
        harness.acceptStop = false
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(15)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.stopCount == 1 && harness.waitingForPoll })
        #expect(observer.hasObservedAssertion)
        harness.acceptStop = true
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(14)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(harness.stopCount == 1)
        harness.clock = harness.clock.addingTimeInterval(1)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.stopCount == 2 })
        harness.finish(observer)
    }

    @Test("network recovery waits a full minute for the meeting assertion to return")
    @MainActor func outageRecoveryGraceInPollingLoop() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        observer.observeNetwork(.unavailable)
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(55)
        observer.observeNetwork(.available)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(59)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForProbe })
        harness.finishProbe(true)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(harness.stopCount == 0)
        harness.clock = harness.clock.addingTimeInterval(1)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.stopCount == 1 })
        harness.finish(observer)
    }

    @Test("the same meeting returning after an outage keeps the recording running")
    @MainActor func outageMeetingReturnsInPollingLoop() async {
        let harness = MeetingAutoStopObserverHarness()
        let observer = harness.makeObserver()
        harness.start(observer)
        #expect(await harness.waitUntil { harness.waitingForPoll })
        observer.observeNetwork(.unavailable)
        harness.assertion = false
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(60)
        observer.observeNetwork(.available)
        harness.assertion = true
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        harness.clock = harness.clock.addingTimeInterval(600)
        harness.advancePoll()
        #expect(await harness.waitUntil { harness.waitingForPoll })
        #expect(observer.hasObservedAssertion)
        #expect(harness.stopCount == 0)
        harness.finish(observer)
    }
    @Test("Clamshell microphone warning appears once per built-in input episode")
    func clamshellMicWarning() {
        var state = MeetingClamshellMicWarningState()
        func check(_ closed: Bool, _ builtIn: Bool?, _ expected: Bool) {
            let result = state.update(lidClosed: closed, effectiveInputIsBuiltIn: builtIn)
            #expect(result == expected)
        }
        check(false, true, false)
        check(true, nil, false)
        check(true, false, false)
        check(true, true, true)
        state.markShown()
        check(true, true, false)
        check(true, nil, false)
        check(true, false, false)
        check(true, true, true)
        state.markShown()
        check(false, true, false)
        check(true, true, true)
    }
    @Test("Lid closure preserves recording with an active external display")
    func clamshellPolicy() {
        #expect(!MeetingLidStopPolicy.shouldStop(lidClosed: true, hasActiveExternalDisplay: true))
        #expect(MeetingLidStopPolicy.shouldStop(lidClosed: true, hasActiveExternalDisplay: false))
        #expect(!MeetingLidStopPolicy.shouldStop(lidClosed: false, hasActiveExternalDisplay: false))
        #expect(!MeetingLidStopPolicy.shouldStop(lidClosed: true, hasActiveExternalDisplay: nil))
    }
    @Test("System stop handles preparation and paused capture without stopping twice")
    func systemStopPhases() {
        #expect(MeetingSystemStopAction.action(phase: .preparing) == .cancelPreparation)
        #expect(MeetingSystemStopAction.action(phase: .capturing) == .stopRecording)
        #expect(MeetingSystemStopAction.action(phase: .paused) == .stopRecording)
        #expect(MeetingSystemStopAction.action(phase: .stopping) == .none)
        #expect(MeetingSystemStopAction.action(phase: .stopped) == .none)
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let room = "meet.google.com/aaa-bbbb-ccc"

    @Test("Zoom assertion absence requires a prior positive observation and healthy network knowledge")
    func zoomNeedsObservedAssertion() {
        var facts = MeetingAutoStopFacts()
        facts.observeNetwork(.available, now: now)
        facts.observeAssertion(.absent, now: now)
        #expect(!facts.shouldStop(now: now.addingTimeInterval(600)))
        facts.observeAssertion(.present, now: now)
        facts.observeAssertion(.absent, now: now)
        facts.observeProbe(.reachable, now: now)
        #expect(!facts.shouldStop(now: now.addingTimeInterval(14)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(15)))
        facts.observeNetwork(.unknown, now: now)
        #expect(!facts.shouldStop(now: now.addingTimeInterval(600)))
    }

    @Test("network interruption preserves a recording and assertion recovery cancels loss")
    func zoomReconnect() {
        var facts = MeetingAutoStopFacts()
        facts.observeNetwork(.available, now: now)
        facts.observeAssertion(.present, now: now)
        facts.observeNetwork(.unavailable, now: now)
        facts.observeAssertion(.absent, now: now)
        #expect(!facts.shouldStop(now: now.addingTimeInterval(479)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(480)))
        facts.observeNetwork(.available, now: now.addingTimeInterval(55))
        facts.observeProbe(.reachable, now: now.addingTimeInterval(55))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(114)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(115)))
        facts.observeAssertion(.present, now: now.addingTimeInterval(56))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(600)))
    }

    @Test("recent reconnect is correlated even if loss is observed later")
    func zoomLateLossAndUnknown() {
        var facts = MeetingAutoStopFacts()
        facts.observeNetwork(.available, now: now)
        facts.observeAssertion(.present, now: now)
        facts.observeNetwork(.unavailable, now: now)
        facts.observeNetwork(.unknown, now: now.addingTimeInterval(5))
        facts.observeNetwork(.available, now: now.addingTimeInterval(10))
        facts.observeAssertion(.absent, now: now.addingTimeInterval(20))
        facts.observeProbe(.reachable, now: now.addingTimeInterval(20))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(69)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(70)))
        facts.observeAssertion(.unknown, now: now.addingTimeInterval(71))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(600)))
    }

    @Test("failed connectivity checks extend recovery and successful checks restart grace")
    func zoomCanaryRecovery() {
        var facts = MeetingAutoStopFacts()
        facts.observeNetwork(.available, now: now)
        facts.observeAssertion(.present, now: now)
        facts.observeAssertion(.absent, now: now)
        facts.observeProbe(.unavailable, now: now.addingTimeInterval(5))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(479)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(480)))
        facts.observeProbe(.reachable, now: now.addingTimeInterval(100))
        #expect(!facts.shouldStop(now: now.addingTimeInterval(159)))
        #expect(facts.shouldStop(now: now.addingTimeInterval(160)))
    }

    @Test("assertion monitoring requires attributed meeting sources")
    func zoomSourceEligibility() throws {
        let url = try #require(URL(string: "https://zoom.us/j/123456789"))
        let source = try #require(MeetingAutoStopSource(meetingURL: url))
        #expect(source.assertionTarget == nil)
        let native = candidate(id: "native", url: nil, bundle: "us.zoom.xos")
        #expect(MeetingAutoStopPolicy.matches(candidate: native, source: source))
        #expect(source.refined(with: native).assertionTarget == .zoom)
        #expect(!MeetingAutoStopPolicy.matches(candidate: candidate(id: "native", url: nil, bundle: "us.zoom.xos", media: false), source: source))
        #expect(MeetingAutoStopSource(candidate: candidate(id: "zoom", url: nil, bundle: "us.zoom.xos")).assertionTarget == .zoom)
        #expect(MeetingAutoStopSource(candidate: candidate(id: "zoom", url: "zoom.us/j/123456789", bundle: "com.google.Chrome")).assertionTarget == .browser(bundleID: "com.google.Chrome"))
        #expect(MeetingAutoStopSource(candidate: candidate(url: nil)).assertionTarget == .browser(bundleID: "com.google.Chrome"))
        #expect(MeetingAutoStopSource(candidate: candidate(url: nil, bundle: "com.google.Chrome.helper")).assertionTarget == .browser(bundleID: "com.google.Chrome"))
        #expect(MeetingAutoStopSource(candidate: candidate(url: nil, bundle: "com.example.OtherBrowser")).assertionTarget == nil)
        #expect(MeetingAutoStopSource(candidate: candidate(bundle: "com.microsoft.teams2.helper")).assertionTarget == .teams)
        #expect(MeetingAutoStopSource(candidate: candidate(bundle: "com.cisco.webexmeetingsapp")).assertionTarget == .webex)
        #expect(MeetingRecordingStartOrigin.manual.signalLossSource(explicitSource: nil, recentSource: nil) == nil)
    }

    @Test("a switched calendar recording cannot bind an unrelated desktop call")
    func switchedCalendarNeedsMatchingRoom() throws {
        let url = try #require(URL(string: "https://zoom.us/j/123456789"))
        let source = try #require(MeetingAutoStopSource(meetingURL: url, requiresExactRoomMatch: true))
        let otherCall = candidate(id: "old-call", url: nil, bundle: "us.zoom.xos")
        #expect(!MeetingAutoStopPolicy.matches(candidate: otherCall, source: source))
        let matching = candidate(id: "browser-room", url: source.normalizedURL, bundle: "com.google.Chrome")
        #expect(MeetingAutoStopPolicy.matches(candidate: matching, source: source))
        #expect(source.refined(with: matching).assertionTarget == .browser(bundleID: "com.google.Chrome"))
        #expect(source.refined(with: matching).requiresExactRoomMatch)
    }

    @Test("calendar confirmation keeps a room source when detection has not caught up")
    func confirmationPreservesCalendarSource() throws {
        let url = try #require(URL(string: "https://zoom.us/j/123456789"))
        let selection = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: nil, meetingURL: url)
        let source = try #require(selection.source)
        #expect(selection.origin == .calendarAutoRecord)
        #expect(source.requiresExactRoomMatch)
        #expect(!MeetingAutoStopPolicy.matches(candidate: candidate(id: "other", url: nil, bundle: "us.zoom.xos"), source: source))
        let matching = candidate(id: "matching", url: source.normalizedURL)
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: selection.origin.signalLossSource(explicitSource: source, recentSource: nil))
        tracker.observeBeforeRecordingStarted(candidate: matching)
        tracker.markRecordingStarted(now: now)
        #expect(tracker.source?.assertionTarget == .browser(bundleID: "com.google.Chrome"))
        let shouldStop = tracker.observe(candidate: nil, now: now.addingTimeInterval(16), gracePeriod: 15)
        #expect(shouldStop)
        let unsupported = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: nil, meetingURL: URL(string: "https://chime.aws/123"))
        #expect(unsupported.source == nil && unsupported.origin == .manual)
        let detected = candidate(id: "detected", url: nil, bundle: "us.zoom.xos")
        let selectionWithCandidate = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: detected, meetingURL: url)
        #expect(selectionWithCandidate.origin == .detectedPrompt)
        #expect(selectionWithCandidate.source == MeetingAutoStopSource(candidate: detected))
    }

    @Test("calendar confirmation follows the user's current-call or scheduled-call choice")
    func confirmationChoiceAttribution() throws {
        let previousURL = try #require(URL(string: "https://zoom.us/j/111111111"))
        let scheduledURL = try #require(URL(string: "https://zoom.us/j/222222222"))
        let previousRoom = try #require(MeetingAutoStopSource(meetingURL: previousURL)?.normalizedURL)
        let previousCall = candidate(id: "old-call", url: previousRoom, bundle: "com.google.Chrome")
        let current = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: previousCall, meetingURL: scheduledURL)
        #expect(current.source == MeetingAutoStopSource(candidate: previousCall))
        #expect(current.origin == .detectedPrompt)
        #expect(MeetingAutoStopPolicy.calendarConfirmationHasConflictingRoom(candidate: previousCall, meetingURL: scheduledURL))
        #expect(!MeetingAutoStopPolicy.calendarConfirmationHasConflictingRoom(candidate: previousCall, meetingURL: previousURL))
        #expect(!MeetingAutoStopPolicy.calendarConfirmationHasConflictingRoom(candidate: nil, meetingURL: scheduledURL))

        let joined = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: previousCall, meetingURL: scheduledURL,
                                                                      action: .joinScheduled)
        let scheduledSource = try #require(joined.source)
        #expect(joined.origin == .calendarRecordingSwitch)
        #expect(scheduledSource.requiresExactRoomMatch)
        #expect(!MeetingAutoStopPolicy.matches(candidate: previousCall, source: scheduledSource))
        #expect(!MeetingAutoStopPolicy.matches(candidate: candidate(id: "url-less-old", url: nil, bundle: "us.zoom.xos"), source: scheduledSource))
        let newCall = candidate(id: "new-call", url: scheduledSource.normalizedURL, bundle: "com.google.Chrome")
        #expect(MeetingAutoStopPolicy.matches(candidate: newCall, source: scheduledSource))
        let unsupported = MeetingAutoStopPolicy.calendarConfirmationSource(candidate: previousCall,
            meetingURL: URL(string: "https://chime.aws/123"), action: .joinScheduled)
        #expect(unsupported.source == nil)
        #expect(unsupported.origin.signalLossSource(explicitSource: unsupported.source,
                                                     recentSource: MeetingAutoStopSource(candidate: previousCall)) == nil)
    }

    @Test("switching to an unsupported meeting never binds the previous Zoom call")
    func unsupportedSwitchDoesNotUsePreviousCall() throws {
        let unsupportedURL = try #require(URL(string: "https://chime.aws/123456789"))
        let newSource = MeetingAutoStopSource(meetingURL: unsupportedURL, requiresExactRoomMatch: true)
        #expect(newSource == nil)
        let previousCall = candidate(id: "zoom-old", url: nil, bundle: "us.zoom.xos")
        let previousSource = MeetingAutoStopSource(candidate: previousCall)
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: MeetingRecordingStartOrigin.calendarRecordingSwitch.signalLossSource(
            explicitSource: newSource, recentSource: previousSource
        ))
        tracker.observeBeforeRecordingStarted(candidate: previousCall)
        tracker.markRecordingStarted(now: now)
        #expect(!tracker.isArmed)
        let shouldStop = tracker.observe(candidate: nil, now: now.addingTimeInterval(60), gracePeriod: 15)
        #expect(!shouldStop)

        let supportedURL = try #require(URL(string: "https://zoom.us/j/123456789"))
        let supportedSource = try #require(MeetingAutoStopSource(meetingURL: supportedURL, requiresExactRoomMatch: true))
        #expect(MeetingRecordingStartOrigin.calendarRecordingSwitch.signalLossSource(
            explicitSource: supportedSource, recentSource: previousSource
        ) == supportedSource)
    }

    @Test("assertion signatures are specific to each platform")
    func assertionPatterns() {
        let on = 255
        #expect(MeetingAssertionTarget.zoom.matches(name: "Describe Activity Type", type: "NoDisplaySleepAssertion", level: on))
        #expect(MeetingAssertionTarget.teams.matches(name: "Call in progress", type: "PreventUserIdleDisplaySleep", level: on))
        #expect(!MeetingAssertionTarget.teams.matches(name: "Video Wake Lock", type: "PreventUserIdleDisplaySleep", level: on))
        #expect(MeetingAssertionTarget.webex.matches(name: "On a call", type: "PreventUserIdleDisplaySleep", level: on))
        #expect(!MeetingAssertionTarget.webex.matches(name: "Webex idle", type: "PreventUserIdleDisplaySleep", level: on))
        #expect(!MeetingAssertionTarget.webex.matches(name: "Video Wake Lock", type: "PreventUserIdleDisplaySleep", level: on))
        let browser = MeetingAssertionTarget.browser(bundleID: "com.google.Chrome")
        #expect(browser.matches(name: "WebRTC has active PeerConnections", type: "NoIdleSleepAssertion", level: on))
        #expect(!browser.matches(name: "Video Wake Lock", type: "NoIdleSleepAssertion", level: on))
        #expect(!browser.matches(name: "WebRTC has active PeerConnections", type: "NoIdleSleepAssertion", level: 0))
    }

    private func candidate(
        id: String = "room-a", url: String? = "meet.google.com/aaa-bbbb-ccc",
        bundle: String? = "com.google.Chrome", media: Bool = true,
        suppressionID: String? = "session-a"
    ) -> MeetingCandidate {
        MeetingCandidate(
            id: id, platform: .googleMeet, appName: "Meeting", url: url,
            evidence: media ? [.audioInputProcess] : [.browserURL],
            startedAt: now, meetingTitle: nil, sourceBundleID: bundle,
            suppressionID: suppressionID
        )
    }

    @Test("room identity wins over browser attribution and shared suppression IDs")
    func roomMatching() {
        let source = MeetingAutoStopSource(candidate: candidate())
        let cases: [(MeetingCandidate, Bool)] = [
            (candidate(), true),
            (candidate(id: "calendar-wrapped", suppressionID: "calendar"), true),
            (candidate(id: "audio-fallback", url: nil), true),
            (candidate(id: "new-session", url: nil, suppressionID: "new"), true),
            (candidate(id: "helper", url: nil, bundle: "com.google.Chrome.helper", suppressionID: "new"), true),
            (candidate(id: "foreground", url: nil, media: false, suppressionID: "new"), false),
            (candidate(id: "safari", url: nil, bundle: "com.apple.Safari", suppressionID: "new"), false),
            (candidate(id: "unattributed", url: nil, bundle: nil, suppressionID: "new"), false),
            (candidate(id: "room-b", url: "meet.google.com/zzz-yyyy-xxx", suppressionID: "new"), false),
            // Even a reused browser session or candidate ID cannot override a conflicting URL.
            (candidate(url: "meet.google.com/zzz-yyyy-xxx"), false)
        ]
        for (observed, expected) in cases {
            #expect(MeetingAutoStopPolicy.matches(candidate: observed, source: source) == expected)
        }
    }

    @Test("native source survives new helper/session identity, but not another app")
    func nativeMatching() {
        let source = MeetingAutoStopSource(candidate: candidate(url: nil, bundle: "com.microsoft.teams2"))
        #expect(MeetingAutoStopPolicy.matches(
            candidate: candidate(id: "new", url: nil, bundle: "com.microsoft.teams2.helper", suppressionID: "new"), source: source
        ))
        #expect(!MeetingAutoStopPolicy.matches(
            candidate: candidate(id: "new", url: nil, bundle: "us.zoom.xos", suppressionID: "new"), source: source
        ))
    }

    @Test("URL-only sources need observation and retain identity during refinement")
    func refinement() throws {
        let url = try #require(URL(string: "https://\(room)?authuser=0"))
        let source = try #require(MeetingAutoStopSource(meetingURL: url))
        #expect(source.candidateID == "googleMeet:\(room)")
        #expect(source.normalizedURL == room && !source.hasObservedCandidate)
        #expect(!MeetingAutoStopPolicy.matches(candidate: candidate(id: "fallback", url: nil), source: source))
        let refined = source.refined(with: candidate())
        #expect(refined.sourceBundleID == "com.google.Chrome" && refined.hasObservedCandidate)
        #expect(refined.suppressionID == "session-a")
        #expect(refined.normalizedURL == room)
        let partial = source.refined(with: candidate(id: "partial", url: nil, suppressionID: nil))
        #expect(partial.suppressionID == source.suppressionID)
        #expect(MeetingAutoStopSource(candidate: candidate()).hasObservedCandidate)
    }

    @Test("source-backed origins warn without stopping recording", arguments: [
        MeetingRecordingStartOrigin.manual, .detectedPrompt, .calendarAutoRecord,
        .scheduledMeetingPrompt, .joinAndRecord, .calendarRecordingSwitch
    ])
    func startOrigin(origin: MeetingRecordingStartOrigin) {
        let explicit = MeetingAutoStopSource(candidate: candidate())
        let recent = MeetingAutoStopSource(candidate: candidate(id: "recent", url: nil))
        let tracksSource = origin != .manual
        let expectedSignalLoss: MeetingSignalLossResponse = tracksSource ? .warnOnly : .transcriptInactivity
        #expect(origin.tracksMeetingSource == tracksSource)
        #expect(origin.signalLossResponse == expectedSignalLoss)
        #expect(origin.signalLossSource(explicitSource: explicit, recentSource: recent) == (tracksSource ? explicit : nil))
        #expect(origin.signalLossSource(explicitSource: nil, recentSource: recent) ==
                (tracksSource && origin != .calendarRecordingSwitch ? recent : nil))
    }

    @Test("stopping when the meeting ends applies only to source-backed warnings", arguments: [
        MeetingRecordingStartOrigin.manual, .detectedPrompt, .calendarAutoRecord,
        .scheduledMeetingPrompt, .joinAndRecord, .calendarRecordingSwitch
    ])
    func stopWhenMeetingEnds(origin: MeetingRecordingStartOrigin) {
        let expected: MeetingSignalLossResponse = origin == .manual ? .transcriptInactivity : .stopAfterWarning
        #expect(origin.signalLossResponse.stoppingWhenMeetingEnds(true) == expected)
        #expect(origin.signalLossResponse.stoppingWhenMeetingEnds(false) == origin.signalLossResponse)
        #expect(MeetingSignalLossResponse.stopAfterWarning.stoppingWhenMeetingEnds(false) == .warnOnly)
        #expect(MeetingSignalLossResponse.none.stoppingWhenMeetingEnds(true) == MeetingSignalLossResponse.none)
    }

    @Test("with upstream's auto-stop on, a source it watches is stopped by it alone")
    func assertionAutoStopOwnsCoveredSources() {
        for bundle in ["us.zoom.xos", "com.microsoft.teams2", "com.cisco.webexmeetingsapp", "com.google.Chrome"] {
            let source = MeetingAutoStopSource(candidate: candidate(id: bundle, url: nil, bundle: bundle))
            let stopper = MeetingAutoStopPolicy.meetingEndStopper(
                stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: source
            )
            #expect(stopper == .assertion, "\(bundle)")
            // The signal-loss warning still shows, but only as upstream's advisory warning.
            #expect(MeetingRecordingStartOrigin.detectedPrompt.signalLossResponse
                .stoppingWhenMeetingEnds(stopper == .signalLoss) == .warnOnly)
        }
    }

    @Test("with upstream's auto-stop on, a watched source whose assertion was never seen keeps the signal-loss stop")
    func signalLossStopCoversUnseenAssertions() {
        for bundle in ["us.zoom.xos", "com.microsoft.teams2", "com.google.Chrome"] {
            let source = MeetingAutoStopSource(candidate: candidate(id: bundle, url: nil, bundle: bundle))
            #expect(source.assertionTarget != nil, "\(bundle)")
            let stopper = MeetingAutoStopPolicy.meetingEndStopper(
                stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: false, source: source
            )
            #expect(stopper == .signalLoss, "\(bundle)")
            #expect(MeetingRecordingStartOrigin.detectedPrompt.signalLossResponse
                .stoppingWhenMeetingEnds(stopper == .signalLoss) == .stopAfterWarning)
        }
    }

    @Test("with upstream's auto-stop on, a Slack desktop huddle falls back to the signal-loss stop")
    func signalLossStopCoversUnwatchedSources() {
        let huddle = MeetingAutoStopSource(candidate: candidate(id: "slack-huddle", url: nil, bundle: "com.tinyspeck.slackmacgap"))
        #expect(huddle.assertionTarget == nil)
        let stopper = MeetingAutoStopPolicy.meetingEndStopper(
            stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: huddle
        )
        #expect(stopper == .signalLoss)
        #expect(MeetingRecordingStartOrigin.detectedPrompt.signalLossResponse
            .stoppingWhenMeetingEnds(stopper == .signalLoss) == .stopAfterWarning)
        #expect(MeetingAutoStopPolicy.meetingEndStopper(
            stopRecordingWhenMeetingEnds: false, assertionAutoStopEnabled: true, assertionObserved: true, source: huddle
        ) == MeetingEndStopper.none)
    }

    @Test("with upstream's auto-stop off, the signal-loss stop covers every tracked source as before")
    func signalLossStopWithoutAssertionAutoStop() {
        for bundle in ["us.zoom.xos", "com.google.Chrome", "com.tinyspeck.slackmacgap"] {
            let source = MeetingAutoStopSource(candidate: candidate(id: bundle, url: nil, bundle: bundle))
            #expect(MeetingAutoStopPolicy.meetingEndStopper(
                stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: false, assertionObserved: false, source: source
            ) == .signalLoss, "\(bundle)")
            #expect(MeetingAutoStopPolicy.meetingEndStopper(
                stopRecordingWhenMeetingEnds: false, assertionAutoStopEnabled: false, assertionObserved: false, source: source
            ) == MeetingEndStopper.none, "\(bundle)")
        }
        #expect(MeetingAutoStopPolicy.meetingEndStopper(
            stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: nil
        ) == MeetingEndStopper.none)
    }

    @Test("a calendar source refined to a watched app hands the stop to upstream's auto-stop")
    func refinedSourceChangesStopper() throws {
        let url = try #require(URL(string: "https://zoom.us/j/123456789"))
        let calendar = try #require(MeetingAutoStopSource(meetingURL: url))
        #expect(MeetingAutoStopPolicy.meetingEndStopper(
            stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: calendar
        ) == .signalLoss)
        let refined = calendar.refined(with: candidate(id: "native", url: nil, bundle: "us.zoom.xos"))
        #expect(MeetingAutoStopPolicy.meetingEndStopper(
            stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: refined
        ) == .assertion)
    }

    @Test("an unanswered stopping warning stops the recording; other warnings never do", arguments: [
        (MeetingSignalLossResponse.stopAfterWarning, true),
        (MeetingSignalLossResponse.warnOnly, false),
        (MeetingSignalLossResponse.transcriptInactivity, false)
    ])
    func timeoutStops(response: MeetingSignalLossResponse, stops: Bool) {
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: response)
        #expect(state.isStopPending == stops)
        let stopped = state.markTimedOut()
        #expect(stopped == stops)
        #expect(!state.isStopPending)
        // Like an auto-dismissal, a timeout waits for the source to recover before warning again.
        #expect(!state.canPresentPrompt)
    }

    @Test("closing the warning keeps recording for the rest of the recording")
    func dismissalKeepsRecording() {
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: .stopAfterWarning)
        state.markDismissedByUser()
        #expect(!state.isStopPending)
        let stopped = state.markTimedOut()
        #expect(!stopped)
        state.markSourceRecovered()
        #expect(!state.canPresentPrompt)
        state.resetForRecording()
        #expect(state.canPresentPrompt)
    }

    @Test("renewed remote speech, a recovered source, or a non-timeout close cancels a pending stop")
    func pendingStopCancelled() {
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: .stopAfterWarning)
        state.noteTranscriptActivity(now: now, channel: .system)
        let stoppedAfterSpeech = state.markTimedOut()
        #expect(!stoppedAfterSpeech)

        state.markSourceRecovered()
        state.markPromptPresented(response: .stopAfterWarning)
        state.markSourceRecovered()
        let stoppedAfterRecovery = state.markTimedOut()
        #expect(!stoppedAfterRecovery)

        state.markSourceRecovered()
        state.markPromptPresented(response: .stopAfterWarning)
        state.markAutoDismissed() // Closed because speech resumed, or the panel could not show.
        let stoppedAfterClose = state.markTimedOut()
        #expect(!stoppedAfterClose)

        state.markSourceRecovered()
        state.markPromptPresented(response: .stopAfterWarning)
        state.resetForRecording()
        #expect(!state.isStopPending)
    }

    @Test("upstream's auto-stop taking a recording over cancels a pending stop and closes the warning, which is not the user's answer")
    func assertionTakeoverCancelsPendingStop() {
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: .stopAfterWarning)
        let closesForOurStop = state.noteMeetingEndStopper(.signalLoss)
        #expect(!closesForOurStop)
        #expect(state.isStopPending)

        let closesForUpstreamStop = state.noteMeetingEndStopper(.assertion)
        #expect(closesForUpstreamStop)
        #expect(!state.isStopPending)
        let stopped = state.markTimedOut()
        #expect(!stopped)
        // Not a dismissal: the warning may show again once the source has recovered.
        state.markSourceRecovered()
        #expect(state.canPresentPrompt)

        // An advisory warning promises no stop, so it stays.
        state.markPromptPresented(response: .warnOnly)
        let closesAdvisory = state.noteMeetingEndStopper(.assertion)
        #expect(!closesAdvisory)
    }

    @Test("with the setting on, the user talking in the room after the meeting source is lost still stops")
    func micSpeechAfterSourceLossStops() {
        let response = MeetingRecordingStartOrigin.detectedPrompt.signalLossResponse.stoppingWhenMeetingEnds(true)
        var state = MeetingSignalLossPromptState()
        state.noteTranscriptActivity(now: now, channel: .system) // The remote side's last words.
        // The call has hung up: no app but Muesli holds the microphone.
        state.noteTranscriptActivity(now: now.addingTimeInterval(58), channel: .microphone, otherAppHoldsMicrophone: false)
        // The source has been gone past its grace period: only remote speech defers the warning.
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(60), quietPeriod: 45, response: response))
        state.markPromptPresented(response: response)
        let closesWarning = state.noteTranscriptActivity(
            now: now.addingTimeInterval(70), channel: .microphone, otherAppHoldsMicrophone: false
        )
        #expect(!closesWarning)
        let stopped = state.markTimedOut()
        #expect(stopped)
    }

    @Test("with the setting on, the user speaking while the call app still holds the microphone keeps recording")
    func micSpeechDuringTheCallKeepsRecording() {
        let response = MeetingRecordingStartOrigin.calendarAutoRecord.signalLossResponse.stoppingWhenMeetingEnds(true)
        var state = MeetingSignalLossPromptState()
        state.noteTranscriptActivity(now: now, channel: .system) // The remote side's last words.
        // The user presents at length while the call app (Teams, a browser) still holds the microphone.
        state.noteTranscriptActivity(now: now.addingTimeInterval(58), channel: .microphone, otherAppHoldsMicrophone: true)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(60), quietPeriod: 45, response: response))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(103), quietPeriod: 45, response: response))
        state.markPromptPresented(response: response)
        #expect(state.isStopPending)
        let closesWarning = state.noteTranscriptActivity(
            now: now.addingTimeInterval(110), channel: .microphone, otherAppHoldsMicrophone: true
        )
        #expect(closesWarning)
        #expect(!state.isStopPending)
        let stopped = state.markTimedOut()
        #expect(!stopped)
    }

    @Test("with the setting on, remote speech continuing after the source is lost keeps recording")
    func remoteSpeechKeepsRecording() {
        let response = MeetingRecordingStartOrigin.joinAndRecord.signalLossResponse.stoppingWhenMeetingEnds(true)
        var state = MeetingSignalLossPromptState()
        state.noteTranscriptActivity(now: now.addingTimeInterval(50), channel: .system)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(60), quietPeriod: 45, response: response))
        state.noteTranscriptActivity(now: now.addingTimeInterval(90), channel: .system)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(134), quietPeriod: 45, response: response))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(135), quietPeriod: 45, response: response))
        state.markPromptPresented(response: response)
        let closesWarning = state.noteTranscriptActivity(now: now.addingTimeInterval(140), channel: .system)
        #expect(closesWarning)
        #expect(!state.isStopPending)
        let stopped = state.markTimedOut()
        #expect(!stopped)
    }

    @Test("with the setting on, a stop cancelled by remote speech warns again once the remote side is quiet")
    func cancelledStopWarnsAgain() {
        let response = MeetingSignalLossResponse.stopAfterWarning
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: response)
        state.noteTranscriptActivity(now: now.addingTimeInterval(10), channel: .system)
        #expect(state.canPresentPrompt)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(54.9), quietPeriod: 45, response: response))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(55), quietPeriod: 45, response: response))
        state.markPromptPresented(response: response)
        state.noteTranscriptActivity(now: now.addingTimeInterval(60), channel: .microphone)
        let stopped = state.markTimedOut()
        #expect(stopped)
    }

    @Test("with the setting on, closing the warning keeps recording whatever either side says afterwards")
    func dismissalOutlastsSpeech() {
        let response = MeetingSignalLossResponse.stopAfterWarning
        var state = MeetingSignalLossPromptState()
        state.markPromptPresented(response: response)
        state.markDismissedByUser()
        state.noteTranscriptActivity(now: now.addingTimeInterval(10), channel: .system)
        state.noteTranscriptActivity(now: now.addingTimeInterval(20), channel: .microphone)
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(120), quietPeriod: 45, response: response))
        #expect(!state.canPresentPrompt)
        #expect(!state.isStopPending)
        let stopped = state.markTimedOut()
        #expect(!stopped)
    }

    @Test("with the setting off, speech on either side defers and closes the warning, which never stops", arguments: [
        MeetingTranscriptChannel.microphone, .system
    ])
    func settingOffKeepsUpstreamWarning(channel: MeetingTranscriptChannel) {
        let response = MeetingRecordingStartOrigin.calendarAutoRecord.signalLossResponse.stoppingWhenMeetingEnds(false)
        #expect(response == .warnOnly)
        var state = MeetingSignalLossPromptState()
        state.noteTranscriptActivity(now: now.addingTimeInterval(58), channel: channel)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(60), quietPeriod: 45, response: response))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(103), quietPeriod: 45, response: response))
        state.markPromptPresented(response: response)
        #expect(!state.isStopPending)
        let closesWarning = state.noteTranscriptActivity(now: now.addingTimeInterval(110), channel: channel)
        #expect(closesWarning)
        // As upstream: no further warning until the source recovers, and a timeout never stops.
        #expect(!state.canPresentPrompt)
        let stopped = state.markTimedOut()
        #expect(!stopped)
    }

    @Test("live speaker labels map to transcript channels; unknown labels count as remote")
    func liveSpeakerChannels() {
        #expect(MeetingTranscriptChannel(liveSpeaker: "You") == .microphone)
        #expect(MeetingTranscriptChannel(liveSpeaker: "Others") == .system)
        #expect(MeetingTranscriptChannel(liveSpeaker: "Speaker 2") == .system)
    }

    @Test("manual reminder waits a full quiet period, including an initially empty transcript")
    func manualReminderDeadline() {
        var state = MeetingSignalLossPromptState()
        #expect(state.inactivityDeadline == nil) // Still preparing.
        state.noteTranscriptActivity(now: now) // Recording became active.
        #expect(state.inactivityDeadline == now.addingTimeInterval(45))
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(44.9), quietPeriod: 45))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(45), quietPeriod: 45))
        state.noteTranscriptActivity(now: now.addingTimeInterval(30))
        #expect(state.inactivityDeadline == now.addingTimeInterval(75))
        state.resetForRecording() // Stop/discard or a different recording.
        #expect(state.inactivityDeadline == nil)
    }

    @Test("manual reminders do not repeat until activity resumes, and explicit dismissal lasts for the recording")
    func manualReminderSuppression() {
        var state = MeetingSignalLossPromptState()
        state.noteTranscriptActivity(now: now)
        state.markPromptPresented()
        state.markAutoDismissed()
        #expect(state.inactivityDeadline == nil)
        state.markSourceRecovered()
        state.noteTranscriptActivity(now: now.addingTimeInterval(100))
        #expect(state.inactivityDeadline == now.addingTimeInterval(145))
        state.markDismissedByUser()
        state.markSourceRecovered()
        state.noteTranscriptActivity(now: now.addingTimeInterval(200))
        #expect(state.inactivityDeadline == nil)
        state.resetForRecording()
        state.noteTranscriptActivity(now: now.addingTimeInterval(300))
        #expect(state.inactivityDeadline == now.addingTimeInterval(345))
        #expect(MeetingSignalLossPromptState.notificationDuration == 30)
    }

    @Test("recent transcript activity defers a signal-loss warning")
    func transcriptActivity() {
        var state = MeetingSignalLossPromptState()
        #expect(!state.hasRecentTranscriptActivity(now: now, quietPeriod: 45))
        state.noteTranscriptActivity(now: now)
        #expect(state.hasRecentTranscriptActivity(now: now.addingTimeInterval(44), quietPeriod: 45))
        #expect(!state.hasRecentTranscriptActivity(now: now.addingTimeInterval(45), quietPeriod: 45))
        state.resetForRecording()
        #expect(!state.hasRecentTranscriptActivity(now: now, quietPeriod: 45))
    }

    @Test("source recovery reopens prompts unless the user dismissed them", arguments: [false, true])
    func promptLifetime(dismissed: Bool) {
        var state = MeetingSignalLossPromptState()
        #expect(state.canPresentPrompt)
        state.markPromptPresented()
        #expect(!state.canPresentPrompt)
        if dismissed { state.markDismissedByUser() }
        state.markSourceRecovered()
        #expect(state.canPresentPrompt == !dismissed)
        state.resetForRecording()
        #expect(state.canPresentPrompt)
    }

    @Test("unobserved source cannot auto-stop; confirmed source uses disappearance grace")
    func disappearance() throws {
        var tracker = MeetingAutoStopTracker()
        let url = try #require(URL(string: "https://\(room)"))
        tracker.arm(source: MeetingAutoStopSource(meetingURL: url))
        let shouldStop1 = tracker.observe(candidate: nil, now: now, gracePeriod: 20)
        #expect(!shouldStop1)
        #expect(tracker.lastSeenAt == nil)
        let shouldStop2 = tracker.observe(candidate: candidate(), now: now, gracePeriod: 20)
        #expect(!shouldStop2)
        #expect(tracker.source?.sourceBundleID == "com.google.Chrome")
        #expect(tracker.source?.hasObservedCandidate == true)
        let shouldStop3 = tracker.observe(candidate: nil, now: now.addingTimeInterval(19), gracePeriod: 20)
        #expect(!shouldStop3)
        let shouldStop4 = tracker.observe(candidate: nil, now: now.addingTimeInterval(21), gracePeriod: 20)
        #expect(shouldStop4)
        tracker.disarm()
        #expect(!tracker.isArmed && tracker.lastSeenAt == nil)
    }

    @Test("media fallback extends grace, but a different known room does not")
    func fallbackGrace() {
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: MeetingAutoStopSource(candidate: candidate()))
        let shouldStop5 = tracker.observe(candidate: candidate(), now: now, gracePeriod: 20)
        #expect(!shouldStop5)
        let shouldStop6 = tracker.observe(candidate: candidate(id: "fallback", url: nil, suppressionID: "new"),
                                now: now.addingTimeInterval(30), gracePeriod: 20)
        #expect(!shouldStop6)
        let shouldStop7 = tracker.observe(candidate: nil, now: now.addingTimeInterval(49), gracePeriod: 20)
        #expect(!shouldStop7)
        let shouldStop8 = tracker.observe(candidate: candidate(id: "room-b", url: "meet.google.com/zzz-yyyy-xxx"),
                               now: now.addingTimeInterval(51), gracePeriod: 20)
        #expect(shouldStop8)
    }

    @Test("startup observation starts grace at recording start, not preparation")
    func preparationGrace() throws {
        var tracker = MeetingAutoStopTracker()
        let url = try #require(URL(string: "https://\(room)"))
        tracker.arm(source: MeetingAutoStopSource(meetingURL: url))
        tracker.observeBeforeRecordingStarted(candidate: candidate())
        tracker.markRecordingStarted(now: now.addingTimeInterval(10))
        #expect(tracker.source?.sourceBundleID == "com.google.Chrome")
        let shouldStop9 = tracker.observe(candidate: nil, now: now.addingTimeInterval(29), gracePeriod: 20)
        #expect(!shouldStop9)
        let shouldStop10 = tracker.observe(candidate: nil, now: now.addingTimeInterval(31), gracePeriod: 20)
        #expect(shouldStop10)
    }

    /// Opening a Teams link in the browser leaves Teams' launcher page in a tab while the Teams app runs
    /// the call. The recording of that calendar event must still see the call, so hanging up loses it.
    @Test("a Teams link recording sees the Teams app on the microphone past the launcher page left in the browser")
    func teamsLauncherPageDoesNotHideTheCall() throws {
        let link = try #require(URL(string: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0?context=%7b%7d"))
        let launcher = try #require(MeetingURLNormalizer.normalize(
            "https://teams.microsoft.com/dl/launcher/launcher.html?url=%2F_%23%2Fl%2Fmeetup-join%2F19%3Ameeting_abc&type=meetup-join"
        ))
        let tab = BrowserMeetingContext(bundleID: "com.microsoft.edgemac", appName: "Edge", url: launcher.url,
                                        normalizedID: launcher.id, platform: .teams, isFocused: false)
        let event = CalendarEventContext(id: "event", title: "Synthetic", meetingURL: link)
        let resolver = MeetingCandidateResolver()
        resolver.selfBundleID = "com.muesli.app"
        func resolved(teamsOnMicrophone: Bool, at offset: TimeInterval) -> MeetingCandidate? {
            resolver.resolve(MeetingSignalSnapshot(
                micActive: teamsOnMicrophone, cameraActive: false, calendarEvent: event, runningApps: [],
                browserMeetings: [tab],
                audioInputProcesses: teamsOnMicrophone ? [AudioProcessActivity(
                    pid: 42, bundleID: "com.microsoft.teams2", appName: "Teams", isRunningInput: true, isRunningOutput: false
                )] : [],
                foregroundBundleID: nil, now: now.addingTimeInterval(offset)
            ))
        }
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: MeetingAutoStopSource(meetingURL: link))

        let inCall = tracker.observe(candidate: resolved(teamsOnMicrophone: true, at: 0), now: now, gracePeriod: 20)
        #expect(!inCall)
        #expect(tracker.source?.sourceBundleID == "com.microsoft.teams2")
        #expect(tracker.lastSeenAt == now)
        let justHungUp = tracker.observe(candidate: resolved(teamsOnMicrophone: false, at: 3), now: now.addingTimeInterval(3), gracePeriod: 20)
        #expect(!justHungUp)
        let lost = tracker.observe(candidate: resolved(teamsOnMicrophone: false, at: 21), now: now.addingTimeInterval(21), gracePeriod: 20)
        #expect(lost)
    }

    /// A calendar event's Teams link opens `teams.microsoft.com/meet/<id>` in Edge, which hands the call to
    /// the Teams app; the tab moves on to the launcher page or closes. The recording starts bound to the tab,
    /// and the call is the Teams app's from then on: it runs, however quiet, until the app lets go of the mic.
    @Test("a recording bound to the browser tab that handed its Teams call to the Teams app follows the app")
    func browserTabHandsTheCallToTheTeamsApp() throws {
        let link = try #require(URL(string: "https://teams.microsoft.com/meet/2468013579?p=synthetic"))
        let meetRoom = try #require(MeetingURLNormalizer.normalize(link.absoluteString))
        let launcher = try #require(MeetingURLNormalizer.normalize(
            "https://teams.microsoft.com/dl/launcher/launcher.html?url=%2F_%23%2Fmeet%2F2468013579&type=meet"
        ))
        func tab(_ page: NormalizedMeetingURL) -> BrowserMeetingContext {
            BrowserMeetingContext(bundleID: "com.microsoft.edgemac", appName: "Edge", url: page.url,
                                  normalizedID: page.id, platform: .teams, isFocused: false)
        }
        let event = CalendarEventContext(id: "event", title: "Synthetic", meetingURL: link)
        let resolver = MeetingCandidateResolver()
        resolver.selfBundleID = "com.muesli.app"
        func resolved(tabs: [BrowserMeetingContext], onMicrophone app: String?, at offset: TimeInterval) -> MeetingCandidate? {
            resolver.resolve(MeetingSignalSnapshot(
                micActive: app != nil, cameraActive: app != nil, calendarEvent: event, runningApps: [],
                browserMeetings: tabs,
                audioInputProcesses: app.map { [AudioProcessActivity(
                    pid: 42, bundleID: $0, appName: "Call", isRunningInput: true, isRunningOutput: false
                )] } ?? [],
                foregroundBundleID: nil, now: now.addingTimeInterval(offset)
            ))
        }
        func stopper(_ source: MeetingAutoStopSource?) -> MeetingEndStopper {
            MeetingAutoStopPolicy.meetingEndStopper(
                stopRecordingWhenMeetingEnds: true, assertionAutoStopEnabled: true, assertionObserved: true, source: source
            )
        }

        // Calendar auto-record starts while the tab still shows the event's room: bound to Edge.
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: MeetingAutoStopSource(meetingURL: link))
        tracker.observeBeforeRecordingStarted(candidate: resolved(tabs: [tab(meetRoom)], onMicrophone: "com.microsoft.teams2", at: 0))
        tracker.markRecordingStarted(now: now)
        #expect(tracker.source?.sourceBundleID == "com.microsoft.edgemac")
        let boundToTab = try #require(tracker.source)

        // (a) The tab is on the launcher page, then gone; the Teams app holds the mic and the camera.
        let handedOff = tracker.observe(candidate: resolved(tabs: [tab(launcher)], onMicrophone: "com.microsoft.teams2", at: 5),
                                        now: now.addingTimeInterval(5), gracePeriod: 20)
        #expect(!handedOff)
        #expect(tracker.source?.sourceBundleID == "com.microsoft.teams2")
        #expect(tracker.source?.assertionTarget == .teams)
        #expect(stopper(tracker.source) == .assertion)
        for offset: TimeInterval in [24, 60, 120, 600] {
            let lost = tracker.observe(candidate: resolved(tabs: [], onMicrophone: "com.microsoft.teams2", at: offset),
                                       now: now.addingTimeInterval(offset), gracePeriod: 20)
            #expect(!lost, "\(offset)")
        }
        #expect(tracker.source?.assertionTarget == .teams)

        // (b) The Teams app lets go of the mic: the call is lost after the grace period, as before.
        let justHungUp = tracker.observe(candidate: resolved(tabs: [], onMicrophone: nil, at: 603),
                                         now: now.addingTimeInterval(603), gracePeriod: 20)
        #expect(!justHungUp)
        let hungUp = tracker.observe(candidate: resolved(tabs: [], onMicrophone: nil, at: 621),
                                     now: now.addingTimeInterval(621), gracePeriod: 20)
        #expect(hungUp)

        // (c) Another provider's app on the mic is not this Teams room's call.
        let zoomApp = try #require(resolved(tabs: [], onMicrophone: "us.zoom.xos", at: 700))
        #expect(zoomApp.sourceBundleID == "us.zoom.xos" && zoomApp.url == nil)
        #expect(!MeetingAutoStopPolicy.matches(candidate: zoomApp, source: boundToTab))

        // (d) A Teams app candidate in another room never extends the recording.
        let otherRoom = candidate(id: "teams-other", url: "teams.microsoft.com/meet/1357924680",
                                  bundle: "com.microsoft.teams2", suppressionID: "new")
        #expect(!MeetingAutoStopPolicy.matches(candidate: otherRoom, source: boundToTab))
    }

    /// Join & Record and the calendar recording switches ("Stop, Join, Record", "Stop & Transcribe") open the
    /// event's link and must see that exact room: until a tab shows it, the provider's app on the mic may still be
    /// the previous call. Once it has, the app taking the call over from the tab is this meeting.
    @Test("a Join & Record of a Teams link follows the Teams app only once its tab has shown the exact room")
    func exactRoomJoinFollowsTheTeamsApp() throws {
        let link = try #require(URL(string: "https://teams.microsoft.com/meet/2468013579?p=synthetic"))
        let room = try #require(MeetingURLNormalizer.normalize(link.absoluteString))
        let event = CalendarEventContext(id: "event", title: "Synthetic", meetingURL: link)
        let resolver = MeetingCandidateResolver()
        resolver.selfBundleID = "com.muesli.app"
        func resolved(roomTabOpen: Bool, at offset: TimeInterval) -> MeetingCandidate? {
            resolver.resolve(MeetingSignalSnapshot(
                micActive: true, cameraActive: true, calendarEvent: event, runningApps: [],
                browserMeetings: roomTabOpen ? [BrowserMeetingContext(
                    bundleID: "com.microsoft.edgemac", appName: "Edge", url: room.url,
                    normalizedID: room.id, platform: .teams, isFocused: false
                )] : [],
                audioInputProcesses: [AudioProcessActivity(
                    pid: 42, bundleID: "com.microsoft.teams2", appName: "Teams", isRunningInput: true, isRunningOutput: false
                )],
                foregroundBundleID: nil, now: now.addingTimeInterval(offset)
            ))
        }
        let source = try #require(MeetingAutoStopSource(meetingURL: link, requiresExactRoomMatch: true))
        var tracker = MeetingAutoStopTracker()
        tracker.arm(source: source)

        // (a) The previous Teams call still holds the mic and no tab shows the new room: nothing binds.
        tracker.observeBeforeRecordingStarted(candidate: resolved(roomTabOpen: false, at: 0))
        tracker.markRecordingStarted(now: now)
        let unseen = tracker.observe(candidate: resolved(roomTabOpen: false, at: 5), now: now.addingTimeInterval(5), gracePeriod: 20)
        #expect(!unseen)
        #expect(tracker.source == source)
        #expect(tracker.lastSeenAt == nil)

        // (b) The tab shows the exact room: bound to Edge.
        let inTab = tracker.observe(candidate: resolved(roomTabOpen: true, at: 10), now: now.addingTimeInterval(10), gracePeriod: 20)
        #expect(!inTab)
        #expect(tracker.source?.sourceBundleID == "com.microsoft.edgemac")

        // (c) The tab is gone; the Teams app holds the mic with no room URL. It is this meeting's call.
        for offset: TimeInterval in [15, 34, 130] {
            let lost = tracker.observe(candidate: resolved(roomTabOpen: false, at: offset),
                                       now: now.addingTimeInterval(offset), gracePeriod: 20)
            #expect(!lost, "\(offset)")
        }
        #expect(tracker.source?.sourceBundleID == "com.microsoft.teams2")
        #expect(tracker.source?.assertionTarget == .teams)
        #expect(tracker.source?.requiresExactRoomMatch == true)
    }
}
