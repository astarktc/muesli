import FluidAudio
import Foundation
import MuesliCore

/// The stop path's speakers (voiceprints patch): each "Speaker N" the transcript formatter
/// assigns, with the voice centroid the diarization session accumulated for it and its speech.
enum MeetingSpeakerCapture {
    static func observations(
        segments: [TimedSpeakerSegment],
        centroids: [String: [Float]]
    ) -> [MeetingSpeakerObservation] {
        let labels = TranscriptFormatter.speakerLabels(for: segments)
        var seconds: [String: Double] = [:]
        for segment in segments {
            seconds[segment.speakerId, default: 0] += Double(max(0, segment.durationSeconds))
        }
        return labels
            .map { speakerID, label in
                let speech = seconds[speakerID] ?? 0
                return MeetingSpeakerObservation(
                    key: label,
                    centroid: speech >= VoiceprintExemplars.minimumSpeechSeconds ? centroids[speakerID] : nil,
                    speechSeconds: speech
                )
            }
            .sorted { (MeetingSpeakerLabels.systemSpeakerNumber($0.key) ?? .max) < (MeetingSpeakerLabels.systemSpeakerNumber($1.key) ?? .max) }
    }
}
