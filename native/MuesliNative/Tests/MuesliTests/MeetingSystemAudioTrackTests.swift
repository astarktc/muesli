import Foundation
import MuesliCore
@testable import MuesliNativeApp
import Testing

/// The call's own audio track, kept from a live meeting's stop (voiceprints patch, S5;
/// upstream issue #800). Files hold synthetic bytes.
@MainActor
@Suite("Meeting system audio track", .serialized)
struct MeetingSystemAudioTrackTests {
    private struct Fixture {
        let controller: MuesliController
        let store: DictationStore
        let recordings: URL
        let savedRecording: URL
        let temporarySystemTrack: URL
    }

    private func makeFixture(keep: Bool = true) throws -> Fixture {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-system-track-\(UUID().uuidString)", isDirectory: true)
        let recordings = support.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let savedRecording = recordings.appendingPathComponent("2026-04-01-10-00-00-synthetic.wav")
        try Data("mix".utf8).write(to: savedRecording)
        let temporarySystemTrack = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        try Data("system".utf8).write(to: temporarySystemTrack)

        let configStore = makeTestConfigStore(supportDirectory: support)
        var config = configStore.load()
        config.keepMeetingSystemAudio = keep
        _ = configStore.save(config)
        let store = DictationStore(databaseURL: support.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: FileManager.default.temporaryDirectory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store,
            configStore: configStore
        )
        return Fixture(controller: controller, store: store, recordings: recordings,
                       savedRecording: savedRecording, temporarySystemTrack: temporarySystemTrack)
    }

    private func result(systemTrack: URL?) -> MeetingSessionResult {
        let start = Date(timeIntervalSince1970: 1_775_037_600)
        return MeetingSessionResult(
            title: "Synthetic", originalTitle: "Meeting", calendarEventID: nil, startTime: start,
            endTime: start.addingTimeInterval(60), durationSeconds: 60,
            rawTranscript: "[10:00:00] Speaker 1: Hello.", formattedNotes: "", retainedRecordingURL: nil,
            retainedRecordingError: nil, systemRecordingURL: systemTrack, templateSnapshot: MeetingTemplates.auto.snapshot
        )
    }

    @Test("a finished meeting keeps the call's audio beside its saved recording")
    func keepsTrack() throws {
        let fixture = try makeFixture()
        let persisted = try fixture.controller.persistCompletedMeetingResult(
            result(systemTrack: fixture.temporarySystemTrack),
            preparedRecordingSave: PreparedMeetingRecordingSave(path: fixture.savedRecording.path, error: nil)
        )
        let expected = fixture.recordings.appendingPathComponent("2026-04-01-10-00-00-synthetic.system.wav")
        #expect(try fixture.store.meeting(id: persisted.meetingID)?.systemAudioPath == expected.path)
        #expect(try Data(contentsOf: expected) == Data("system".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.temporarySystemTrack.path))
    }

    @Test("with the setting off, or when the meeting keeps no recording, the call's audio is not kept")
    func keepsNothing() throws {
        let off = try makeFixture(keep: false)
        let withoutSetting = try off.controller.persistCompletedMeetingResult(
            result(systemTrack: off.temporarySystemTrack),
            preparedRecordingSave: PreparedMeetingRecordingSave(path: off.savedRecording.path, error: nil)
        )
        #expect(try off.store.meeting(id: withoutSetting.meetingID)?.systemAudioPath == nil)

        let on = try makeFixture()
        let withoutRecording = try on.controller.persistCompletedMeetingResult(
            result(systemTrack: on.temporarySystemTrack), preparedRecordingSave: .none
        )
        #expect(try on.store.meeting(id: withoutRecording.meetingID)?.systemAudioPath == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: on.recordings.path) == [on.savedRecording.lastPathComponent])
    }

    @Test("deleting the meeting deletes its kept call audio")
    func deleteRemovesTrack() throws {
        let fixture = try makeFixture()
        let persisted = try fixture.controller.persistCompletedMeetingResult(
            result(systemTrack: fixture.temporarySystemTrack),
            preparedRecordingSave: PreparedMeetingRecordingSave(path: fixture.savedRecording.path, error: nil)
        )
        let kept = try #require(try fixture.store.meeting(id: persisted.meetingID)?.systemAudioPath)
        fixture.controller.deleteMeeting(id: persisted.meetingID)
        #expect(!FileManager.default.fileExists(atPath: kept))
        #expect(!FileManager.default.fileExists(atPath: fixture.savedRecording.path))
    }
}
