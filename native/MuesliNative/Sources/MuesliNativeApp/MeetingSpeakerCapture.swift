import FluidAudio
import Foundation
import MuesliCore

/// The stop path's speakers (voiceprints patch): each "Speaker N" the transcript formatter
/// assigns, with the voice centroid the diarization session accumulated for it and its speech.
enum MeetingSpeakerCapture {
    static func observations(
        segments: [TimedSpeakerSegment],
        centroids: [String: [Float]],
        labels: [String: String]? = nil
    ) -> [MeetingSpeakerObservation] {
        let labels = labels ?? TranscriptFormatter.speakerLabels(for: segments)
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
            .sorted { Self.number($0.key) < Self.number($1.key) }
    }

    /// The room microphone's speakers ("Local speaker N") at stop, labelled as `merge` labels them.
    static func micObservations(
        segments: [TimedSpeakerSegment]?,
        centroids: [String: [Float]]
    ) -> [MeetingSpeakerObservation] {
        let labels = TranscriptFormatter.localSpeakerLabels(for: segments)
        guard !labels.isEmpty, let segments else { return [] }
        return observations(segments: segments, centroids: centroids, labels: labels)
    }

    private static func number(_ label: String) -> Int {
        Int(label.split(separator: " ").last ?? "") ?? .max
    }

    /// The backfill's speakers of a past meeting: each voice label of its live transcript the
    /// saved recording's diarization aligns to one cluster, with that cluster's voice, speech
    /// and the stretch of the recording to play it from (`MeetingSpeakerAligner.voiceSample`).
    /// Labels that align to no cluster get no observation.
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
        let aligned: [MeetingSpeakerAligner.Segment] = segments.map {
            .init(cluster: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        }
        let matches = MeetingSpeakerAligner.align(transcript: transcript, timelineStart: timelineStart, segments: aligned)
        return matches.keys.sorted().compactMap { label in
            guard let cluster = matches[label]?.cluster else { return nil }
            let speech = seconds[cluster] ?? 0
            return MeetingSpeakerObservation(
                key: label,
                centroid: speech >= VoiceprintExemplars.minimumSpeechSeconds ? centroids[cluster] : nil,
                speechSeconds: speech,
                sample: MeetingSpeakerAligner.voiceSample(
                    label: label, cluster: cluster, transcript: transcript, timelineStart: timelineStart, segments: aligned
                )
            )
        }
    }
}
