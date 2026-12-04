import Foundation
import MuesliCore

extension Notification.Name {
    /// Posted with the meeting id (`Int64`) when its speakers change, or nil when voices
    /// changed for every meeting.
    static let meetingSpeakersDidChange = Notification.Name("MuesliMeetingSpeakersDidChange")
}

/// Speaker names (our voiceprints patch). Store work runs off the main actor; logs carry
/// counts only, never names, labels or voices.
extension MuesliController {
    func meetingSpeakers(meetingID: Int64) async throws -> [MeetingSpeaker] {
        try await onSpeakerStore { try $0.meetingSpeakers(meetingID: meetingID) }
    }

    /// The meeting's own people, offered first when naming a speaker.
    func meetingSpeakerPeople(meetingID: Int64) async throws -> [MeetingParticipantDraft] {
        try await onSpeakerStore { try $0.meetingSpeakerPeople(meetingID: meetingID) }
    }

    /// Names the speaker whose lines carry `label` as `person`: adds the person to the meeting
    /// unless they attend, then rewrites the speaker's lines to `nameLabel`.
    func nameMeetingSpeaker(
        meetingID: Int64,
        label: String,
        at timestamp: String?,
        person: MeetingSpeakerPerson,
        nameLabel: String
    ) async throws {
        try await onSpeakerStore { store in
            let personID = try store.addMeetingSpeakerPerson(meetingID: meetingID, person)
            try store.nameMeetingSpeaker(
                meetingID: meetingID, label: label, at: timestamp, personID: personID, nameLabel: nameLabel
            )
        }
        NotificationCenter.default.post(name: .meetingParticipantsDidChange, object: meetingID)
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    func unnameMeetingSpeaker(meetingID: Int64, speakerKey: String) async throws {
        try await onSpeakerStore { try $0.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: speakerKey) }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    func speakerNamesDidChange(meetingID: Int64?, transcriptChanged: Bool) {
        if transcriptChanged { syncAppState() }
        NotificationCenter.default.post(name: .meetingSpeakersDidChange, object: meetingID)
    }

    func onSpeakerStore<T: Sendable>(_ operation: @escaping @Sendable (DictationStore) throws -> T) async throws -> T {
        let databaseURL = speakerNamesDatabaseURL
        return try await Task.detached(priority: .userInitiated) {
            try operation(DictationStore(databaseURL: databaseURL))
        }.value
    }
}
