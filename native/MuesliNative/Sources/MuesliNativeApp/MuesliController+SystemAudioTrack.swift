import Foundation
import MuesliCore

/// The call's own audio track (voiceprints patch, S5; upstream issue #800). The stop path's
/// temporary system-audio file (16 kHz mono WAV) is moved beside the meeting's saved recording
/// as `<recording name>.system.wav` and recorded in `system_audio_path`, so later work (a
/// re-embedding, a re-transcription) has a clean remote channel. Kept only while the setting is
/// on and only with a saved recording: no recording, no call track. Deleting the meeting, or
/// declining its recording, deletes it; "Clear all meetings" empties its directory. Send never
/// carries it.
extension MuesliController {
    static func keptSystemAudioURL(forRecording recordingPath: String) -> URL {
        let recording = URL(fileURLWithPath: recordingPath)
        return recording.deletingPathExtension().appendingPathExtension("system").appendingPathExtension("wav")
    }

    /// Moves the stop's system track beside `savedRecordingPath`; nil when nothing is kept.
    /// A failed move keeps nothing (the temporary file is cleaned up with the others).
    func keepMeetingSystemAudio(_ temporaryURL: URL?, besideRecording savedRecordingPath: String?) -> String? {
        guard config.keepMeetingSystemAudio, let temporaryURL,
              let savedRecordingPath, !savedRecordingPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              FileManager.default.fileExists(atPath: temporaryURL.path) else { return nil }
        let destination = Self.keptSystemAudioURL(forRecording: savedRecordingPath)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            return destination.path
        } catch {
            fputs("[meeting] could not keep the call's audio track: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
            return nil
        }
    }

    /// Deletes a kept system track; a missing file is fine.
    func deleteKeptSystemAudio(at path: String?) {
        guard let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              FileManager.default.fileExists(atPath: path) else { return }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            fputs("[meeting] could not delete a kept call audio track: \(ContentPrivacy.shared.logDescription(error))\n", stderr)
        }
    }
}
