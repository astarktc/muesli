import Foundation
import SQLite3

extension DictationStore {
    /// Sets or clears a meeting's kept call audio track (voiceprints patch, S5).
    public func updateMeetingSystemAudioPath(id: Int64, path: String?) throws {
        try withChatDatabase { db in
            try Self.voiceExecute(
                "UPDATE meetings SET system_audio_path = ?, updated_at = ? WHERE id = ?",
                [path.map(VoiceValue.text) ?? .null, .real(Date().timeIntervalSince1970), .integer(id)], db: db
            )
        }
    }
}
