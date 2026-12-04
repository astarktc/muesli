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

    /// The backfill's speakers of a past meeting: each voice label of its live transcript the
    /// saved recording's diarization aligns to one cluster, with that cluster's voice and
    /// speech. Labels that align to no cluster get no observation.
    static func backfillObservations(
        transcript: String,
        timelineStart: Date,
        segments: [TimedSpeakerSegment],
        centroids: [String: [Float]]
    ) -> [MeetingSpeakerObservation] {
        var seconds: [String: Double] = [:]
        for segment in segments {
            seconds[segment.speakerId, default: 0] += Double(max(0, segment.durationSeconds))
        }
        let matches = MeetingSpeakerAligner.align(
            transcript: transcript,
            timelineStart: timelineStart,
            segments: segments.map {
                .init(cluster: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
            }
        )
        return matches.keys.sorted().compactMap { label in
            guard let cluster = matches[label]?.cluster else { return nil }
            let speech = seconds[cluster] ?? 0
            return MeetingSpeakerObservation(
                key: label,
                centroid: speech >= VoiceprintExemplars.minimumSpeechSeconds ? centroids[cluster] : nil,
                speechSeconds: speech
            )
        }
    }
}
