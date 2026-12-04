import FluidAudio
import Foundation
import MuesliCore

/// The backfill of past meetings (voiceprints patch, S4): diarizes each saved recording for its
/// voices only, aligns them to the labels the live transcript already has, and lets the store
/// propose people for review. Never re-transcribes, never touches a summary. Logs carry counts,
/// never titles, names or voices.
extension MuesliController {
    func speakerBackfillQueue() async throws -> [SpeakerBackfillMeeting] {
        try await onSpeakerStore { try $0.speakerBackfillQueue() }
    }

    /// Records one past meeting's voices and proposals. A missing or unreadable recording still
    /// records the meeting's labels (without voices), so it is not taken again and a one-on-one
    /// can still be proposed. Cancellation records nothing.
    func backfillSpeakers(
        of meeting: SpeakerBackfillMeeting,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws {
        var observations: [MeetingSpeakerObservation] = []
        if FileManager.default.fileExists(atPath: meeting.recordingPath) {
            let coordinator = transcriptionCoordinator
            await coordinator.preloadDiarizer(trigger: .unspecified)
            try Task.checkCancellation()
            do {
                let result = try await coordinator.diarizeRecordedAudioWithCentroids(
                    at: URL(fileURLWithPath: meeting.recordingPath), progress: progress
                )
                observations = MeetingSpeakerCapture.backfillObservations(
                    transcript: meeting.transcript, timelineStart: meeting.timelineStart,
                    segments: result.segments, centroids: result.speakerCentroids
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                fputs("[speakers] backfill: meeting \(meeting.meetingID) could not be diarized; labels recorded without voices\n", stderr)
            }
        }
        try Task.checkCancellation()
        let captured = observations
        try await onSpeakerStore { try $0.recordBackfillSpeakers(meetingID: meeting.meetingID, observations: captured) }
        fputs("[speakers] backfill: meeting \(meeting.meetingID) recorded \(captured.count) voices\n", stderr)
        speakerNamesDidChange(meetingID: meeting.meetingID, transcriptChanged: false)
    }

    func speakerBackfillReview() async throws -> [SpeakerBackfillProposal] {
        try await onSpeakerStore { try $0.speakerBackfillReview() }
    }

    func refreshSpeakerBackfillProposals() async throws {
        try await onSpeakerStore { try $0.refreshSpeakerBackfillProposals() }
        speakerNamesDidChange(meetingID: nil, transcriptChanged: false)
    }

    func rejectSpeakerBackfillProposal(meetingID: Int64, speakerKey: String) async throws {
        try await onSpeakerStore { try $0.rejectSpeakerBackfillProposal(meetingID: meetingID, speakerKey: speakerKey) }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: false)
    }

    func undoSpeakerBackfill(meetingID: Int64) async throws {
        try await onSpeakerStore { try $0.undoSpeakerBackfill(meetingID: meetingID) }
        speakerNamesDidChange(meetingID: meetingID, transcriptChanged: true)
    }

    func selfPerson() async -> SpeakerSelfPerson? {
        (try? await onSpeakerStore { try $0.selfPerson() }) ?? nil
    }

    func proposedSelfPerson() async -> SpeakerSelfPerson? {
        (try? await onSpeakerStore { try $0.proposedSelfPerson() }) ?? nil
    }

    func setSelfPerson(_ personID: String) async throws {
        try await onSpeakerStore { try $0.setSelfPerson(personID) }
        speakerNamesDidChange(meetingID: nil, transcriptChanged: false)
    }
}
