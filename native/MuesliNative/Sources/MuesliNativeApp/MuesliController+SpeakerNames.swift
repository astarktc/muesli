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
        at line: MeetingSpeakerRewrite.LineRef?,
        person: MeetingSpeakerPerson,
        nameLabel: String
    ) async throws {
        try await onSpeakerStore { store in
            let personID = try store.addMeetingSpeakerPerson(meetingID: meetingID, person)
            try store.nameMeetingSpeaker(
                meetingID: meetingID, label: label, at: line, personID: personID, nameLabel: nameLabel
            )
        }
        NotificationCenter.default.post(name: .meetingParticipantsDidChange, object: meetingID)
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// "This is me": the speaker whose lines carry `label` becomes you, shown as "You", and its
    /// voice an exemplar of yours. You must have been chosen (`setSelfPerson`).
    func nameMeetingSpeakerAsMe(meetingID: Int64, label: String, at line: MeetingSpeakerRewrite.LineRef?) async throws {
        try await onSpeakerStore { store in
            guard let me = try store.selfPerson() else { throw MeetingSpeakerNamingError.personNotFound }
            try store.nameMeetingSpeaker(meetingID: meetingID, label: label, at: line, personID: me.personID, nameLabel: "You")
        }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// Confirms an automatic or suggested match under `nameLabel`: its voice becomes an
    /// exemplar, and the person joins the meeting's people unless they attend.
    /// `expecting` is the person shown, so a match that changed meanwhile is not confirmed.
    func confirmMeetingSpeaker(meetingID: Int64, speakerKey: String, nameLabel: String, expecting personID: String?) async throws {
        try await onSpeakerStore {
            try $0.confirmMeetingSpeaker(meetingID: meetingID, speakerKey: speakerKey, nameLabel: nameLabel, expecting: personID)
        }
        NotificationCenter.default.post(name: .meetingParticipantsDidChange, object: meetingID)
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// Accepts a suggestion or a backfill proposal under the person's name ("You" for you),
    /// while it still proposes `expecting`, the person shown.
    func acceptMeetingSpeakerProposal(meetingID: Int64, speakerKey: String, expecting personID: String?) async throws {
        try await onSpeakerStore {
            try $0.acceptMeetingSpeakerProposal(meetingID: meetingID, speakerKey: speakerKey, expecting: personID)
        }
        NotificationCenter.default.post(name: .meetingParticipantsDidChange, object: meetingID)
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// Undoes an automatic name or rejects a suggestion (the person is not offered again for
    /// this speaker), or removes a name given by hand; only while its person is `expecting`,
    /// the person shown.
    func unnameMeetingSpeaker(meetingID: Int64, speakerKey: String, expecting personID: String?) async throws {
        try await onSpeakerStore { try $0.unnameMeetingSpeaker(meetingID: meetingID, speakerKey: speakerKey, expecting: personID) }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// "Not <name>": takes back a name the summary gave this speaker, and only this one.
    func revertSummaryName(meetingID: Int64, speakerKey: String, expecting label: String) async throws {
        try await onSpeakerStore { try $0.revertSummaryName(meetingID: meetingID, speakerKey: speakerKey, expecting: label) }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    /// The stop path's hook (`MeetingSession.meetingSpeakersRecorder`): records the meeting's
    /// call speakers, then its in-room microphone speakers, and returns the transcript to keep.
    /// On a store failure the transcript stays as diarized.
    func recordMeetingSpeakers(
        meetingID: Int64,
        transcript: String,
        system: [MeetingSpeakerObservation],
        mic: [MeetingSpeakerObservation] = []
    ) async -> String {
        // Calendar people decide who a voice may be; let their persistence finish first.
        _ = try? await meetingParticipants(meetingID: meetingID)
        var transcript = transcript
        for (channel, observations) in [("system", system), ("mic", mic)] where !observations.isEmpty {
            do {
                let current = transcript
                transcript = try await onSpeakerStore {
                    try $0.recordMeetingSpeakers(meetingID: meetingID, transcript: current, channel: channel, observations: observations)
                }
            } catch {
                fputs("[speakers] meeting \(meetingID): could not record \(observations.count) \(channel) speakers\n", stderr)
            }
        }
        return transcript
    }

    /// How many voices "Forget voice" would delete for the person.
    func storedVoiceprintCount(personID: String) async -> Int {
        (try? await onSpeakerStore { try $0.storedVoiceprintCount(personID: personID) }) ?? 0
    }

    /// "Forget voice": deletes the person's exemplars.
    func forgetVoice(personID: String) async throws {
        let removed = try await onSpeakerStore { try $0.forgetVoice(personID: personID) }
        fputs("[speakers] forgot \(removed) voiceprints\n", stderr)
        speakerNamesDidChange(meetingID: nil, transcriptChanged: false)
    }

    /// The purge sweep: at launch and after meetings are deleted or cleared.
    func purgeOrphanedVoiceData() {
        Task {
            do {
                let removed = try await onSpeakerStore { try $0.purgeOrphanedVoiceData() }
                if removed.speakers + removed.voiceprints > 0 {
                    fputs("[speakers] purged \(removed.speakers) speaker rows, \(removed.voiceprints) voiceprints\n", stderr)
                }
            } catch {
                fputs("[speakers] purge failed\n", stderr)
            }
        }
    }

    /// A re-transcription relabels every speaker, so the meeting's speaker rows no longer
    /// describe its transcript. With the re-transcription's voices, the rows are replaced and
    /// names come back by voice (`rerecordMeetingSpeakers`); without them, the rows go.
    func meetingWasRetranscribed(meetingID: Int64, voices: RecordedAudioDiarizationResult? = nil) {
        Task {
            if let voices {
                // Labelled exactly as the re-transcription's formatter labelled them.
                let observations = MeetingSpeakerCapture.observations(segments: voices.segments, centroids: voices.speakerCentroids)
                do {
                    try await onSpeakerStore { try $0.rerecordMeetingSpeakers(meetingID: meetingID, observations: observations) }
                } catch {
                    fputs("[speakers] meeting \(meetingID): could not re-record \(observations.count) speakers after re-transcription\n", stderr)
                    try? await onSpeakerStore { try $0.deleteMeetingSpeakers(meetingID: meetingID) }
                }
            } else {
                try? await onSpeakerStore { try $0.deleteMeetingSpeakers(meetingID: meetingID) }
            }
            speakerNamesDidChange(meetingID: meetingID, transcriptChanged: voices != nil)
        }
    }

    func speakerNamesDidChange(meetingID: Int64?, transcriptChanged: Bool) {
        if transcriptChanged { syncAppState() }
        NotificationCenter.default.post(name: .meetingSpeakersDidChange, object: meetingID)
        // Upstream's record of the labels follows ours (`followRelabel`), so its views reload too.
        if transcriptChanged { NotificationCenter.default.post(name: .meetingSpeakerAttributionsDidChange, object: meetingID) }
    }

    func onSpeakerStore<T: Sendable>(_ operation: @escaping @Sendable (DictationStore) throws -> T) async throws -> T {
        let databaseURL = speakerNamesDatabaseURL
        return try await Task.detached(priority: .userInitiated) {
            try operation(DictationStore(databaseURL: databaseURL))
        }.value
    }
}
