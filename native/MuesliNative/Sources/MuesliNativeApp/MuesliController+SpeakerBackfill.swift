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

    /// Records one past meeting's voices and proposals. A missing recording still records the
    /// meeting's labels (without voices), so it is not taken again and a one-on-one can still be
    /// proposed. A recording that fails to diarize records the labels too, but the store queues
    /// the meeting again (`SpeakerBackfillScan.failed`). Cancellation records nothing.
    ///
    /// The voices are aligned to the transcript the meeting had when queued. When the store
    /// reports that the transcript or the recording changed meanwhile (Edit Transcript during
    /// the scan, say), the meeting is aligned again as it is now, from the same diarization
    /// while the recording is the same; after `backfillAlignAttempts` it stays queued.
    func backfillSpeakers(
        of queued: SpeakerBackfillMeeting,
        progress: @escaping @Sendable (Double) async -> Void
    ) async throws {
        var meeting = queued
        var diarized: (path: String, result: BackfillDiarization)?
        for _ in 0..<Self.backfillAlignAttempts {
            if diarized?.path != meeting.recordingPath {
                diarized = (meeting.recordingPath, try await diarizeForBackfill(meeting, progress: progress))
            }
            let scan: SpeakerBackfillScan
            switch diarized?.result ?? .missing {
            case .voices(let result):
                scan = .voices(MeetingSpeakerCapture.backfillObservations(
                    transcript: meeting.alignmentTranscript, timelineStart: meeting.timelineStart,
                    segments: result.segments, centroids: result.speakerCentroids
                ))
            case .missing: scan = .voices([])
            case .failed: scan = .failed
            }
            try Task.checkCancellation()
            let scanned = meeting
            switch try await onSpeakerStore({ try $0.recordBackfillSpeakers(scanned, scan: scan) }) {
            case .recorded:
                if case .voices(let voices) = scan {
                    fputs("[speakers] backfill: meeting \(meeting.meetingID) recorded \(voices.count) voices\n", stderr)
                } else {
                    fputs("[speakers] backfill: meeting \(meeting.meetingID) recorded labels only; queued again\n", stderr)
                }
                speakerNamesDidChange(meetingID: meeting.meetingID, transcriptChanged: false)
                return
            case .notQueued:
                return
            case .changed:
                fputs("[speakers] backfill: meeting \(meeting.meetingID) changed during the scan; aligning again\n", stderr)
                guard let current = try await onSpeakerStore({ try $0.speakerBackfillQueue(meetingID: scanned.meetingID) }).first
                else { return }
                meeting = current
            }
        }
        fputs("[speakers] backfill: meeting \(meeting.meetingID) kept changing; left queued\n", stderr)
    }

    static let backfillAlignAttempts = 3

    private enum BackfillDiarization {
        case voices(RecordedAudioDiarizationResult)
        /// The recording file is gone.
        case missing
        /// The recording could not be diarized (unreadable, or the diarizer failed).
        case failed
    }

    private func diarizeForBackfill(
        _ meeting: SpeakerBackfillMeeting, progress: @escaping @Sendable (Double) async -> Void
    ) async throws -> BackfillDiarization {
        guard FileManager.default.fileExists(atPath: meeting.recordingPath) else { return .missing }
        let coordinator = transcriptionCoordinator
        await coordinator.preloadDiarizer(trigger: .unspecified)
        try Task.checkCancellation()
        do {
            return .voices(try await coordinator.diarizeRecordedAudioWithCentroids(
                at: URL(fileURLWithPath: meeting.recordingPath), progress: progress
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            fputs("[speakers] backfill: meeting \(meeting.meetingID) could not be diarized\n", stderr)
            return .failed
        }
    }

    func speakerBackfillReview() async throws -> [SpeakerBackfillProposal] {
        try await onSpeakerStore { try $0.speakerBackfillReview() }
    }

    func refreshSpeakerBackfillProposals() async throws {
        try await onSpeakerStore { try $0.refreshSpeakerBackfillProposals() }
        speakerNamesDidChange(meetingID: nil, transcriptChanged: false)
    }

    func rejectSpeakerBackfillProposal(meetingID: Int64, speakerKey: String, expecting personID: String) async throws {
        try await onSpeakerStore {
            try $0.rejectSpeakerBackfillProposal(meetingID: meetingID, speakerKey: speakerKey, expecting: personID)
        }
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
