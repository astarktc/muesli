import Foundation
import CoreGraphics

struct MeetingClamshellMicWarningState {
    private(set) var hasWarned = false

    mutating func update(lidClosed: Bool, effectiveInputIsBuiltIn: Bool?) -> Bool {
        guard lidClosed else { hasWarned = false; return false }
        guard let effectiveInputIsBuiltIn else { return false }
        guard effectiveInputIsBuiltIn else { hasWarned = false; return false }
        guard !hasWarned else { return false }
        return true
    }

    mutating func markShown() { hasWarned = true }
}

enum MeetingLidStopPolicy {
    static func shouldStop(lidClosed: Bool, hasActiveExternalDisplay: Bool?) -> Bool {
        lidClosed && hasActiveExternalDisplay == false
    }

    static func hasActiveExternalDisplay() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).contains {
            CGDisplayIsBuiltin($0) == 0 && CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0
        }
    }
}

enum MeetingSystemStopAction: Equatable {
    case none, cancelPreparation, stopRecording

    static func action(phase: MeetingCapturePhase) -> Self {
        switch phase {
        case .preparing: .cancelPreparation
        case .capturing, .paused: .stopRecording
        case .stopping, .stopped: .none
        }
    }
}

enum MeetingRecordingStartOrigin: Equatable {
    case manual
    case detectedPrompt
    case calendarAutoRecord
    case scheduledMeetingPrompt
    case joinAndRecord
    case calendarRecordingSwitch

    var tracksMeetingSource: Bool {
        switch self {
        case .manual:
            return false
        case .detectedPrompt, .calendarAutoRecord, .scheduledMeetingPrompt, .joinAndRecord, .calendarRecordingSwitch:
            return true
        }
    }

    var signalLossResponse: MeetingSignalLossResponse {
        switch self {
        case .manual:
            return .transcriptInactivity
        case .detectedPrompt:
            return .warnOnly
        case .calendarAutoRecord, .scheduledMeetingPrompt, .joinAndRecord, .calendarRecordingSwitch:
            return .warnOnly
        }
    }

    func signalLossSource(
        explicitSource: MeetingAutoStopSource?,
        recentSource: @autoclosure () -> MeetingAutoStopSource?
    ) -> MeetingAutoStopSource? {
        switch self {
        case .manual:
            return nil
        case .calendarRecordingSwitch:
            return explicitSource
        case .detectedPrompt, .calendarAutoRecord, .scheduledMeetingPrompt, .joinAndRecord:
            return explicitSource ?? recentSource()
        }
    }
}

enum MeetingSignalLossResponse: Equatable {
    case none
    case warnOnly
    /// Warn first; stop the recording if the warning times out with no user decision.
    case stopAfterWarning
    case transcriptInactivity

    /// Applies the opt-in "stop recording when the meeting ends" setting. Only a
    /// source-backed warning can stop; manual reminders and untracked recordings never do.
    func stoppingWhenMeetingEnds(_ enabled: Bool) -> MeetingSignalLossResponse {
        switch self {
        case .warnOnly, .stopAfterWarning:
            return enabled ? .stopAfterWarning : .warnOnly
        case .none, .transcriptInactivity:
            return self
        }
    }
}

/// Which automatic stop may end a source-tracked recording. Exactly one owns it at any
/// moment, so the two can never both stop (or both warn about stopping) one recording.
enum MeetingEndStopper: Equatable {
    case none
    /// Upstream's "Stop recording when a meeting ends" (`meeting_auto_stop_enabled`): the
    /// call app's power assertion, for the sources it watches (Zoom, Teams, Webex, browsers).
    case assertion
    /// Our "Meeting signal lost" stop (`stop_recording_when_meeting_ends`): the fallback for
    /// every other tracked source, such as a Slack desktop huddle, or for all of them while
    /// upstream's setting is off.
    case signalLoss
}

/// The side of a meeting that live transcript text came from.
enum MeetingTranscriptChannel: Equatable {
    /// The user's microphone: the user, and anyone else talking in the room.
    case microphone
    /// System audio: the remote participants.
    case system

    /// MeetingSession labels live microphone text "You" and system-audio text "Others".
    /// Any other label counts as remote, which can only keep a recording going.
    init(liveSpeaker: String) {
        self = liveSpeaker == "You" ? .microphone : .system
    }
}

struct MeetingSignalLossPromptState: Equatable {
    private(set) var isPromptSuppressed = false
    private(set) var isDismissedForRecording = false
    private(set) var lastTranscriptActivityAt: Date?
    /// The last speech that shows the call is still going: remote speech, or the user's own while
    /// another app (the call) holds the microphone.
    private(set) var lastCallSpeechAt: Date?
    /// The visible warning stops the recording if it times out unanswered.
    private(set) var isStopPending = false

    static let transcriptQuietPeriod: TimeInterval = 45
    static let notificationDuration: TimeInterval = 30

    var inactivityDeadline: Date? {
        guard canPresentPrompt, let lastTranscriptActivityAt else { return nil }
        return lastTranscriptActivityAt.addingTimeInterval(Self.transcriptQuietPeriod)
    }

    var canPresentPrompt: Bool {
        !isPromptSuppressed && !isDismissedForRecording
    }

    mutating func resetForRecording() {
        isPromptSuppressed = false
        isDismissedForRecording = false
        lastTranscriptActivityAt = nil
        lastCallSpeechAt = nil
        isStopPending = false
    }

    /// Records transcript activity and returns whether it shows the meeting is still
    /// going on, which closes a visible warning. `channel` is nil for activity that is
    /// not speech (the recording starting or resuming). A pending stop listens to speech
    /// in the call only: remote speech, or the user's own while another app than Muesli
    /// (`otherAppHoldsMicrophone`, the call) still holds the microphone. Once the call has
    /// let go of the microphone, the user talking in the room must not cancel it. Call
    /// speech cancels it and lets the warning return once the call has been quiet for the
    /// quiet period again.
    @discardableResult
    mutating func noteTranscriptActivity(
        now: Date, channel: MeetingTranscriptChannel? = nil, otherAppHoldsMicrophone: Bool = false
    ) -> Bool {
        lastTranscriptActivityAt = now
        let isCallSpeech = channel == .system || (channel == .microphone && otherAppHoldsMicrophone)
        if isCallSpeech { lastCallSpeechAt = now }
        guard isStopPending else { return true }
        guard isCallSpeech else { return false }
        isStopPending = false
        isPromptSuppressed = false
        return true
    }

    /// Whether recent transcript activity defers the warning. A stopping warning
    /// judges the meeting by speech in the call only, so speech in the room after the
    /// call cannot keep an ended meeting recording.
    func hasRecentTranscriptActivity(
        now: Date,
        quietPeriod: TimeInterval,
        response: MeetingSignalLossResponse = .warnOnly
    ) -> Bool {
        let lastActivity = response == .stopAfterWarning ? lastCallSpeechAt : lastTranscriptActivityAt
        guard let lastActivity else { return false }
        return now.timeIntervalSince(lastActivity) < quietPeriod
    }

    mutating func markPromptPresented(response: MeetingSignalLossResponse = .warnOnly) {
        isPromptSuppressed = true
        isStopPending = response == .stopAfterWarning && !isDismissedForRecording
    }

    mutating func markSourceRecovered() {
        isPromptSuppressed = false
        isStopPending = false
    }

    /// Closing the warning means "keep recording" for the rest of this recording.
    mutating func markDismissedByUser() {
        isPromptSuppressed = true
        isDismissedForRecording = true
        isStopPending = false
    }

    /// The warning closed without timing out: speech resumed, or it could not be shown.
    mutating func markAutoDismissed() {
        isPromptSuppressed = true
        isStopPending = false
    }

    /// Which automatic stop owns the recording changed while a warning may be up. When upstream's
    /// assertion auto-stop takes over, a pending stop of ours is cancelled and its warning must
    /// close, so two countdowns never run and "close this to keep recording" never shows beside
    /// upstream's stop. Not the user's answer: like an auto-dismissal, the warning returns only
    /// after the source recovers. Returns whether the visible warning must close.
    mutating func noteMeetingEndStopper(_ stopper: MeetingEndStopper) -> Bool {
        guard stopper == .assertion, isStopPending else { return false }
        markAutoDismissed()
        return true
    }

    /// The warning ran its full duration with no user decision. Returns whether
    /// that timeout stops the recording.
    mutating func markTimedOut() -> Bool {
        let stops = isStopPending && !isDismissedForRecording
        markAutoDismissed()
        return stops
    }
}

struct MeetingAutoStopSource: Equatable {
    let candidateID: String?
    let suppressionID: String?
    let normalizedURL: String?
    let sourceBundleID: String?
    let hasObservedCandidate: Bool
    let requiresExactRoomMatch: Bool

    var assertionTarget: MeetingAssertionTarget? {
        guard hasObservedCandidate, let bundle = sourceBundleID else { return nil }
        let same = MeetingAutoStopPolicy.bundleIDsReferToSameApp
        if same(bundle, "us.zoom.xos") { return .zoom }
        if ["com.microsoft.teams2", "com.microsoft.teams"].contains(where: { same(bundle, $0) }) { return .teams }
        if ["com.webex.meetingmanager", "com.cisco.webexmeetingsapp"].contains(where: { same(bundle, $0) }) { return .webex }
        // A source exists only for an accepted detected or calendar recording.
        // Chromium's assertion is process-wide, so another tab can prolong or
        // be mistaken for this meeting; absence alone never arms the observer.
        guard let root = MeetingCandidateResolver.browserApps.keys.first(where: { same(bundle, $0) }) else { return nil }
        return .browser(bundleID: root)
    }

    private init(
        candidateID: String?,
        suppressionID: String?,
        normalizedURL: String?,
        sourceBundleID: String?,
        hasObservedCandidate: Bool,
        requiresExactRoomMatch: Bool
    ) {
        self.candidateID = candidateID
        self.suppressionID = suppressionID
        self.normalizedURL = normalizedURL
        self.sourceBundleID = sourceBundleID
        self.hasObservedCandidate = hasObservedCandidate
        self.requiresExactRoomMatch = requiresExactRoomMatch
    }

    init(candidate: MeetingCandidate) {
        self.candidateID = candidate.id
        self.suppressionID = candidate.suppressionID
        self.normalizedURL = candidate.url
        self.sourceBundleID = candidate.sourceBundleID
        self.hasObservedCandidate = true
        self.requiresExactRoomMatch = false
    }

    init?(meetingURL: URL, requiresExactRoomMatch: Bool = false) {
        guard let normalized = MeetingURLNormalizer.normalize(meetingURL.absoluteString) else {
            return nil
        }
        self.candidateID = normalized.id
        self.suppressionID = normalized.id
        self.normalizedURL = normalized.url
        self.sourceBundleID = nil
        self.hasObservedCandidate = false
        self.requiresExactRoomMatch = requiresExactRoomMatch
    }

    func refined(with candidate: MeetingCandidate) -> MeetingAutoStopSource {
        let refinedSuppressionID = candidate.suppressionID == candidate.id
            ? suppressionID ?? candidate.suppressionID
            : candidate.suppressionID
        // A browser tab that handed its call to the provider's own app is rebound to that app,
        // so the app's call assertion, not the browser's, decides when the meeting ends.
        let handedToNativeApp = MeetingAutoStopPolicy.isNativeAppHandoff(candidate: candidate, source: self)
        return MeetingAutoStopSource(
            candidateID: candidateID ?? candidate.id,
            suppressionID: refinedSuppressionID,
            normalizedURL: normalizedURL ?? candidate.url,
            sourceBundleID: handedToNativeApp ? candidate.sourceBundleID : sourceBundleID ?? candidate.sourceBundleID,
            hasObservedCandidate: true,
            requiresExactRoomMatch: requiresExactRoomMatch
        )
    }
}

struct MeetingAutoStopTracker: Equatable {
    private(set) var source: MeetingAutoStopSource?
    private(set) var lastSeenAt: Date?
    private var observedBeforeRecordingStarted = false

    var isArmed: Bool {
        source != nil
    }

    mutating func arm(source: MeetingAutoStopSource?) {
        self.source = source
        lastSeenAt = nil
        observedBeforeRecordingStarted = false
    }

    mutating func disarm() {
        source = nil
        lastSeenAt = nil
        observedBeforeRecordingStarted = false
    }

    mutating func observeBeforeRecordingStarted(candidate: MeetingCandidate?) {
        guard let currentSource = source,
              let candidate,
              MeetingAutoStopPolicy.matches(candidate: candidate, source: currentSource) else {
            return
        }
        source = currentSource.refined(with: candidate)
        observedBeforeRecordingStarted = true
    }

    mutating func markRecordingStarted(now: Date) {
        guard observedBeforeRecordingStarted, lastSeenAt == nil else { return }
        lastSeenAt = now
        observedBeforeRecordingStarted = false
    }

    mutating func observe(
        candidate: MeetingCandidate?,
        now: Date,
        gracePeriod: TimeInterval
    ) -> Bool {
        guard let currentSource = source else {
            return false
        }

        if let candidate,
           MeetingAutoStopPolicy.matches(candidate: candidate, source: currentSource) {
            source = currentSource.refined(with: candidate)
            lastSeenAt = now
            return false
        }

        guard let lastSeenAt else {
            return false
        }

        return now.timeIntervalSince(lastSeenAt) >= gracePeriod
    }
}

enum MeetingAutoStopPolicy {
    /// Upstream's assertion observer runs exactly when its setting is on and the source has an
    /// assertion target (`MuesliController.syncMeetingAssertionAutoStop`); the signal-loss stop
    /// stands aside for those sources once the observer has actually seen the call's assertion,
    /// so a call whose assertion never shows (an app build without it, a failed read) still
    /// stops by signal loss. The source can be refined while recording, so callers decide again
    /// at the moment a stop would happen.
    static func meetingEndStopper(
        stopRecordingWhenMeetingEnds: Bool,
        assertionAutoStopEnabled: Bool,
        assertionObserved: Bool,
        source: MeetingAutoStopSource?
    ) -> MeetingEndStopper {
        guard let source else { return .none }
        if assertionAutoStopEnabled, assertionObserved, source.assertionTarget != nil { return .assertion }
        return stopRecordingWhenMeetingEnds ? .signalLoss : .none
    }

    enum CalendarConfirmationAction {
        case transcribeCurrent
        case joinScheduled
    }

    static func calendarConfirmationHasConflictingRoom(candidate: MeetingCandidate?, meetingURL: URL?) -> Bool {
        guard let candidateRoom = candidate?.url,
              let scheduledRoom = meetingURL.flatMap({ MeetingAutoStopSource(meetingURL: $0)?.normalizedURL }) else { return false }
        return candidateRoom != scheduledRoom
    }

    static func calendarConfirmationSource(candidate: MeetingCandidate?, meetingURL: URL?,
                                           action: CalendarConfirmationAction = .transcribeCurrent)
        -> (source: MeetingAutoStopSource?, origin: MeetingRecordingStartOrigin) {
        if action == .joinScheduled {
            return (meetingURL.flatMap { MeetingAutoStopSource(meetingURL: $0, requiresExactRoomMatch: true) },
                    .calendarRecordingSwitch)
        }
        if let candidate {
            return (MeetingAutoStopSource(candidate: candidate), .detectedPrompt)
        }
        if let source = meetingURL.flatMap({ MeetingAutoStopSource(meetingURL: $0, requiresExactRoomMatch: true) }) {
            return (source, .calendarAutoRecord)
        }
        return (nil, .manual)
    }

    static func matches(candidate: MeetingCandidate, source: MeetingAutoStopSource) -> Bool {
        // Missing room evidence permits a media fallback; conflicting room
        // evidence must never extend the original recording, even in one browser.
        if let room = source.normalizedURL, let candidateRoom = candidate.url,
           room != candidateRoom { return false }
        if candidate.id == source.candidateID
            || candidate.suppressionID == source.suppressionID
            || (source.normalizedURL != nil && candidate.url == source.normalizedURL) {
            return true
        }
        // Calendar and join-link sources start with a room URL but no desktop
        // bundle. Allow matching desktop input attribution to refine that source;
        // a running process or a browser URL alone cannot bind it. A source that must see its
        // exact room (Join & Record, a calendar recording switch) never binds this way: the
        // provider's app on the mic may still be the previous call.
        if source.sourceBundleID == nil, !source.requiresExactRoomMatch,
           isProviderAppOnMicrophone(candidate: candidate, source: source) {
            return true
        }
        if isNativeAppHandoff(candidate: candidate, source: source) { return true }
        guard let sourceBundle = source.sourceBundleID,
              let candidateBundle = candidate.sourceBundleID,
              bundleIDsReferToSameApp(sourceBundle, candidateBundle) else { return false }
        // Native sources have no room identity. Browser sources need observed
        // media attribution when their room URL is temporarily unavailable.
        return source.normalizedURL == nil
            || (source.hasObservedCandidate && candidate.evidence.contains(.audioInputProcess))
    }

    private static let providerApps = [
        ("zoom", "us.zoom.xos"), ("teams", "com.microsoft.teams2"), ("teams", "com.microsoft.teams"),
        ("webex", "com.webex.meetingmanager"), ("webex", "com.cisco.webexmeetingsapp"),
    ]

    /// The source room's own provider app (Zoom, Teams or Webex) holds the microphone, with no
    /// room URL of its own. The provider comes from the room URL, else from the candidate id.
    private static func isProviderAppOnMicrophone(candidate: MeetingCandidate, source: MeetingAutoStopSource) -> Bool {
        guard candidate.url == nil,
              candidate.evidence.contains(.audioInputProcess),
              let bundle = candidate.sourceBundleID,
              let provider = source.normalizedURL.flatMap({ MeetingURLNormalizer.normalize($0)?.platform.rawValue })
                ?? source.candidateID?.split(separator: ":").first.map(String.init) else { return false }
        return providerApps.contains { $0.0 == provider && bundleIDsReferToSameApp(bundle, $0.1) }
    }

    /// Opening a Teams, Zoom or Webex link in the browser hands the call to the provider's own app,
    /// and the tab moves on to a launcher page or closes. A recording bound to that tab follows the
    /// app once it holds the microphone; `MeetingAutoStopSource.refined(with:)` rebinds it there.
    /// This holds for a source that must see its exact room too: it is bound to a browser only
    /// once a tab showed that room (no other candidate matches its room-derived identity), so the
    /// app taking the call over from that tab is this meeting, not the previous call.
    static func isNativeAppHandoff(candidate: MeetingCandidate, source: MeetingAutoStopSource) -> Bool {
        guard source.hasObservedCandidate,
              let sourceBundle = source.sourceBundleID,
              MeetingCandidateResolver.browserApps.keys.contains(where: { bundleIDsReferToSameApp(sourceBundle, $0) })
        else { return false }
        return isProviderAppOnMicrophone(candidate: candidate, source: source)
    }

    static func bundleIDsReferToSameApp(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = lhs.lowercased()
        let rhs = rhs.lowercased()
        return lhs == rhs || lhs.hasPrefix("\(rhs).") || rhs.hasPrefix("\(lhs).")
    }
}
