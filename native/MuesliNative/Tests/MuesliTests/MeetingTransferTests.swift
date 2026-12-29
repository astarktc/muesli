import Foundation
import SQLite3
import Testing
@testable import MuesliCore

/// Two synthetic Muesli installs (temporary support directories, each with its own database)
/// exchange a meeting through a bundle directory, the way the sender and receiver do over ssh.
@Suite("Meeting transfer")
struct MeetingTransferTests {
    struct Install {
        let supportDirectory: URL
        let store: DictationStore

        init(root: URL, name: String) throws {
            supportDirectory = root.appendingPathComponent(name, isDirectory: true)
            store = DictationStore(databaseURL: supportDirectory.appendingPathComponent("muesli.db"))
            try store.migrateIfNeeded()
        }
    }

    struct Fixture {
        let root: URL
        let sender: Install
        let receiver: Install
        let senderIdentity = MeetingTransferIdentity(instanceID: "5B7E2D1A-0C9F-4E7B-8B1D-2F6A3C4D5E6F", name: "Studio Mac")
        let appVersion = "1.2.3-test.1"

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("meeting-transfer-tests-\(UUID().uuidString)", isDirectory: true)
            sender = try Install(root: root, name: "sender")
            receiver = try Install(root: root, name: "receiver")
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }

        func bundleDirectory(_ name: String = "bundle") -> URL {
            root.appendingPathComponent(name, isDirectory: true)
        }

        func receiverService() -> MeetingTransferReceiver {
            MeetingTransferReceiver(store: receiver.store, supportDirectory: receiver.supportDirectory, name: "Office Mac")
        }

        func export(_ meetingID: Int64, into name: String = "bundle", appVersion: String? = nil) throws -> URL {
            let directory = bundleDirectory(name)
            _ = try MeetingTransfer.exportBundle(
                meetingID: meetingID,
                from: sender.store,
                origin: senderIdentity,
                appVersion: appVersion ?? self.appVersion,
                into: directory
            )
            return directory
        }

        var receiverRecordings: URL {
            receiver.supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        }

        func receiverRecordingFiles() throws -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: receiverRecordings.path)) ?? []).sorted()
        }
    }

    static let recordingBytes = Data((0..<4096).map { UInt8($0 % 251) })
    static let start = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21T14:13:20Z
    static let end = start.addingTimeInterval(1_800)

    /// A finished meeting on the sender, in folder Customers › Acme, with calendar data,
    /// one calendar attendee, one manually added contact, typed notes and a saved recording.
    func makeSenderMeeting(_ fixture: Fixture, title: String = "Quarterly planning") throws -> Int64 {
        let store = fixture.sender.store
        let customers = try store.createFolder(name: "Customers")
        let acme = try store.createFolder(name: "Acme", parentID: customers)
        let recordings = fixture.sender.supportDirectory.appendingPathComponent("meeting-recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        let recording = recordings.appendingPathComponent("2026-09-21T13-33-20_Quarterly-planning.m4a")
        try Self.recordingBytes.write(to: recording)
        let id = try store.insertMeeting(
            title: title,
            calendarEventID: nil,
            startTime: Self.start,
            endTime: Self.end,
            rawTranscript: "[13:33:20] You: Let's review the plan.\n[13:33:31] Speaker 2: Sounds good.",
            formattedNotes: "## Summary\nThe plan was reviewed.",
            micAudioPath: nil,
            systemAudioPath: nil,
            savedRecordingPath: recording.path,
            selectedTemplateID: "builtin-standup",
            selectedTemplateName: "Standup",
            selectedTemplateKind: .builtin,
            selectedTemplatePrompt: "Summarize as a standup.",
            calendarOccurrence: CalendarOccurrenceReference(
                provider: .eventKit,
                calendarID: "calendar-1",
                eventID: "event-1",
                seriesID: nil,
                originalStartTime: Self.start
            ),
            visualContext: "Slides: Q4 roadmap",
            folderID: acme
        )
        try store.updateMeetingManualNotes(id: id, manualNotes: "Bring the budget sheet.")
        try store.attachCalendarMeetingParticipants(meetingID: id, participants: [
            MeetingParticipantDraft(participantIdentifier: "email:dana@example.test", displayName: "Dana Example", emailAddress: "dana@example.test"),
        ])
        try store.attachMeetingParticipant(meetingID: id, participant: MeetingParticipantDraft(
            participantIdentifier: "contact:ABCD-1234:ABPerson",
            displayName: "Robin Example"
        ))
        return id
    }

    @Test("a sent meeting appears on the receiver with its date, folder, people, notes and recording")
    func roundTripCreatesMeeting() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let bundle = try fixture.export(senderID)

        let receipt = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: false)

        #expect(receipt.status == .created)
        let received = try #require(try fixture.receiver.store.meeting(id: receipt.meetingID))
        #expect(received.title == "Quarterly planning")
        #expect(received.startTime == "2026-09-21T14:13:20Z")
        #expect(received.durationSeconds == 1_800)
        #expect(received.rawTranscript == "[13:33:20] You: Let's review the plan.\n[13:33:31] Speaker 2: Sounds good.")
        #expect(received.formattedNotes == "## Summary\nThe plan was reviewed.")
        #expect(received.manualNotes == "Bring the budget sheet.")
        #expect(received.selectedTemplateName == "Standup")
        #expect(received.selectedTemplateKind == .builtin)
        #expect(received.selectedTemplatePrompt == "Summarize as a standup.")
        #expect(received.calendarOccurrence?.eventID == "event-1")
        #expect(received.visualContext == "Slides: Q4 roadmap")
        #expect(received.status == .completed)
        #expect(received.source == .meeting)

        let folders = try fixture.receiver.store.listFolders()
        let customers = try #require(folders.first { $0.name == "Customers" && $0.parentID == nil })
        let acme = try #require(folders.first { $0.name == "Acme" && $0.parentID == customers.id })
        #expect(received.folderID == acme.id)

        let people = try fixture.receiver.store.listMeetingParticipants(meetingID: receipt.meetingID)
        #expect(people.map(\.displayName) == ["Dana Example", "Robin Example"])
        #expect(people.first?.emailAddress == "dana@example.test")
        #expect(!people.contains { $0.participantIdentifier.hasPrefix("contact:") })

        let recordingPath = try #require(received.savedRecordingPath)
        let receiverRecordings = fixture.receiver.supportDirectory
            .appendingPathComponent("meeting-recordings", isDirectory: true).standardizedFileURL.path
        #expect(URL(fileURLWithPath: recordingPath).deletingLastPathComponent().standardizedFileURL.path == receiverRecordings)
        #expect(try Data(contentsOf: URL(fileURLWithPath: recordingPath)) == Self.recordingBytes)

        let origin = try #require(try fixture.receiver.store.meetingTransferOrigins().first { $0.localMeetingID == receipt.meetingID })
        #expect(origin.originName == "Studio Mac")
    }

    @Test("separate and previous notes arrive as they are, with the images they show; a damaged image is refused")
    func notesLayoutAndImagesArrive() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let shown = UUID().uuidString, gone = UUID().uuidString, unrelated = UUID().uuidString
        let senderImages = fixture.sender.supportDirectory.appendingPathComponent("Meeting Note Images", isDirectory: true)
        try FileManager.default.createDirectory(at: senderImages, withIntermediateDirectories: true)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        try png.write(to: senderImages.appendingPathComponent("\(shown).image"))
        try Data([9]).write(to: senderImages.appendingPathComponent("\(unrelated).image"))
        let senderID = try makeSenderMeeting(fixture)
        let notes = "Budget ![Image](muesli-note-image:\(shown)?width=320) and ![Image](muesli-note-image:\(gone))"
        try fixture.sender.store.updateMeetingManualNotes(id: senderID, manualNotes: notes)
        // A meeting from before separate notes: its first replacement summary moves it over and
        // keeps the old document.
        var db: OpaquePointer?
        try #require(sqlite3_open(fixture.sender.store.resolvedDatabaseURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "UPDATE meetings SET notes_layout_version = 0 WHERE id = \(senderID)", nil, nil, nil) == SQLITE_OK)
        try fixture.sender.store.updateMeetingSummary(
            id: senderID, title: "Quarterly planning", formattedNotes: "## Summary\nNew.", selectedTemplateID: "t",
            selectedTemplateName: "Standup", selectedTemplateKind: .builtin, selectedTemplatePrompt: ""
        )
        let sent = try #require(try fixture.sender.store.meeting(id: senderID))
        try #require(sent.hasSeparateUserNotes && sent.previousNotes != nil)

        let bundle = try fixture.export(senderID)
        let receipt = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: false)

        let received = try #require(try fixture.receiver.store.meeting(id: receipt.meetingID))
        #expect(received.hasSeparateUserNotes)
        #expect(received.previousNotes == sent.previousNotes)
        #expect(received.manualNotes == sent.manualNotes)
        #expect(received.formattedNotes == "## Summary\nNew.")
        let receiverImages = fixture.receiver.supportDirectory.appendingPathComponent("Meeting Note Images", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: receiverImages.path) == ["\(shown).image"])
        #expect(try Data(contentsOf: receiverImages.appendingPathComponent("\(shown).image")) == png)

        // A damaged copy here is repaired by the next send; a damaged one in the bundle is refused.
        try Data([7]).write(to: receiverImages.appendingPathComponent("\(shown).image"))
        _ = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: true)
        #expect(try Data(contentsOf: receiverImages.appendingPathComponent("\(shown).image")) == png)
        try Data([0]).write(to: bundle.appendingPathComponent("\(shown).image"))
        #expect(throws: MeetingTransferError.noteImageMismatch) {
            try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: true)
        }
    }

    @Test("someone a summary found, removed on the receiver, is not added again by its next summary")
    func foundParticipantStaysRemoved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        func kimFound(in meetingID: Int64) -> MeetingParticipantDraft {
            MeetingParticipantDraft(participantIdentifier: "ocr:meeting:\(meetingID):name:kim-example", displayName: "Kim Example")
        }
        try #require(try fixture.sender.store.attachDiscoveredMeetingParticipants(meetingID: senderID, participants: [kimFound(in: senderID)]) == 1)
        let store = fixture.receiver.store
        let id = try fixture.receiverService().receive(bundleAt: try fixture.export(senderID), replaceExisting: false).meetingID
        let kim = try #require(try store.listMeetingParticipants(meetingID: id).first { $0.displayName == "Kim Example" })
        #expect(!kim.participantIdentifier.contains("kim"), "the sender's identifier stays on the sender")

        try store.removeMeetingParticipant(meetingID: id, participantIdentifier: kim.participantIdentifier)
        #expect(try store.attachDiscoveredMeetingParticipants(meetingID: id, participants: [kimFound(in: id)]) == 0)
    }

    @Test("a replace drops the receiver's speaker attributions of the transcript it replaces")
    func replaceDropsStaleAttributions() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let bundle = try fixture.export(senderID)
        let id = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: false).meetingID
        try fixture.receiver.store.renameMeetingSpeaker(meetingID: id, currentLabel: "Speaker 2", newLabel: "Dana Example")
        try #require(try fixture.receiver.store.listMeetingSpeakerAttributions(meetingID: id).count == 1)

        _ = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: true)
        #expect(try fixture.receiver.store.listMeetingSpeakerAttributions(meetingID: id).isEmpty)
    }

    @Test("a re-send is refused unless replacing, and a replace updates the same meeting in place")
    func resendReplacesInPlace() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let firstRecording = try #require(try fixture.receiver.store.meeting(id: first.meetingID)?.savedRecordingPath)

        try fixture.sender.store.updateMeetingTitle(id: senderID, title: "Quarterly planning (final)")
        try fixture.sender.store.updateMeetingNotes(id: senderID, formattedNotes: "## Summary\nRevised.")

        let refused = try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: false)
        #expect(refused == MeetingTransferReceipt(status: .alreadyReceived, meetingID: first.meetingID))
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.title == "Quarterly planning")

        let replaced = try receiver.receive(bundleAt: try fixture.export(senderID, into: "third"), replaceExisting: true)
        #expect(replaced == MeetingTransferReceipt(status: .updated, meetingID: first.meetingID))
        let updated = try #require(try fixture.receiver.store.meeting(id: first.meetingID))
        #expect(updated.title == "Quarterly planning (final)")
        #expect(updated.formattedNotes == "## Summary\nRevised.")
        #expect(try fixture.receiver.store.recentMeetings(limit: 10).count == 1)
        #expect(try fixture.receiver.store.listMeetingParticipants(meetingID: first.meetingID).count == 2)
        #expect(try fixture.receiver.store.listFolders().count == 2)
        let newRecording = try #require(updated.savedRecordingPath)
        #expect(newRecording != firstRecording)
        #expect(FileManager.default.fileExists(atPath: newRecording))
        #expect(!FileManager.default.fileExists(atPath: firstRecording))
    }

    /// A meeting of the receiver's own with the calendar attendee Dana, the same person as on the sender.
    func makeReceiverMeetingWithDana(_ fixture: Fixture) throws -> Int64 {
        let store = fixture.receiver.store
        let id = try store.insertMeeting(
            title: "Dana one-on-one", calendarEventID: nil, startTime: Self.start.addingTimeInterval(-86_400),
            endTime: Self.start.addingTimeInterval(-84_600), rawTranscript: "[09:00:00] You: Hello.",
            formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        try store.attachCalendarMeetingParticipants(meetingID: id, participants: [
            MeetingParticipantDraft(participantIdentifier: "email:dana@example.test", displayName: "Dana Example", emailAddress: "dana@example.test"),
        ])
        return id
    }

    @Test("received people join the receiver's People: found by search and linked to its own meetings with them")
    func receivedPeopleResolveIntoPeople() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ownMeeting = try makeReceiverMeetingWithDana(fixture)
        let dana = try #require(try fixture.receiver.store.searchMeetingPeople(query: "Dana").first)
        let senderID = try makeSenderMeeting(fixture)

        let receipt = try fixture.receiverService().receive(bundleAt: try fixture.export(senderID), replaceExisting: false)

        // Dana is the receiver's existing person, now also in the received meeting.
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "Dana") == [dana])
        let related = try fixture.receiver.store.relatedMeetings(meetingID: ownMeeting)
        #expect(related.map(\.meetingID) == [receipt.meetingID])
        #expect(related.first?.sharedNames == ["Dana Example"])
        // Robin, a Contact on the sender, is a new person here, found by name.
        let robin = try fixture.receiver.store.searchMeetingPeople(query: "Robin")
        #expect(robin.map(\.displayName) == ["Robin Example"])
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "").count == 2)
    }

    @Test("a replace keeps each received person and duplicates none; a person the sender removed leaves People")
    func replaceKeepsPeople() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let people = try fixture.receiver.store.searchMeetingPeople(query: "")
        #expect(people.map(\.displayName) == ["Dana Example", "Robin Example"])

        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: true)
        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "third"), replaceExisting: true)
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "") == people)
        #expect(try fixture.receiver.store.listMeetingParticipants(meetingID: first.meetingID).map(\.displayName)
            == ["Dana Example", "Robin Example"])

        let robin = try #require(try fixture.sender.store.listMeetingParticipants(meetingID: senderID).last)
        try fixture.sender.store.removeMeetingParticipant(meetingID: senderID, participantIdentifier: robin.participantIdentifier)
        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "fourth"), replaceExisting: true)
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "").map(\.displayName) == ["Dana Example"])
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "Dana") == people.filter { $0.displayName == "Dana Example" })

        // A calendar-only person keeps following attendee edits on this Mac, as a local one does.
        try fixture.sender.store.attachCalendarMeetingParticipants(meetingID: senderID, participants: [
            MeetingParticipantDraft(participantIdentifier: "email:dana@example.test", displayName: "Dana Updated", emailAddress: "dana@example.test"),
        ])
        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "fifth"), replaceExisting: true)
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "Dana").map(\.displayName) == ["Dana Updated"])
    }

    @Test("two sources the sender holds as one person arrive as one person")
    func senderPersonArrivesAsOnePerson() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let store = fixture.sender.store
        // On the sender, Robin's Contact also attended by calendar; the user merged the two.
        try store.attachMeetingParticipant(meetingID: senderID, participant: MeetingParticipantDraft(
            participantIdentifier: "contact:ABCD-1234:ABPerson", displayName: "Robin Example", emailAddress: "robin@example.test"
        ))
        try store.attachCalendarMeetingParticipants(meetingID: senderID, participants: [
            MeetingParticipantDraft(participantIdentifier: "email:robin@example.test", displayName: "Robin E.", emailAddress: "robin@example.test"),
        ])
        let robins = try store.searchMeetingPeople(query: "Robin")
        #expect(robins.count == 2)
        let contact = try #require(robins.first { $0.displayName == "Robin Example" }?.personID)
        let calendar = try #require(robins.first { $0.displayName == "Robin E." }?.personID)
        try store.mergeMeetingPeople(targetID: contact, sourceID: calendar)
        #expect(try store.listMeetingParticipants(meetingID: senderID).count == 2)

        let receipt = try fixture.receiverService().receive(bundleAt: try fixture.export(senderID), replaceExisting: false)

        #expect(try fixture.receiver.store.listMeetingParticipants(meetingID: receipt.meetingID).map(\.displayName)
            == ["Dana Example", "Robin Example"])
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "Robin").count == 1)
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "robin@example.test").map(\.displayName) == ["Robin Example"])
    }

    @Test("several sources the sender merged into one person each keep their snapshot, and the sender's displayed one shows")
    func mergedSourcesKeepTheirSnapshots() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let store = fixture.sender.store
        // Two Contacts cards with one email, added to the meeting and merged into one person on the sender.
        try store.attachMeetingParticipant(meetingID: senderID, participant: MeetingParticipantDraft(
            participantIdentifier: "contact:1111-AAAA:ABPerson", displayName: "Robin Primary", emailAddress: "robin.p@example.test"
        ))
        try store.attachMeetingParticipant(meetingID: senderID, participant: MeetingParticipantDraft(
            participantIdentifier: "contact:2222-BBBB:ABPerson", displayName: "Robin Duplicate", emailAddress: "robin.p@example.test"
        ))
        let primary = try #require(try store.searchMeetingPeople(query: "Primary").first?.personID)
        let duplicate = try #require(try store.searchMeetingPeople(query: "Duplicate").first?.personID)
        try store.mergeMeetingPeople(targetID: primary, sourceID: duplicate)
        let shown = ["Dana Example", "Robin Example", "Robin Primary"]
        #expect(try store.listMeetingParticipants(meetingID: senderID).map(\.displayName) == shown)

        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        for name in ["second", "third", nil] {
            #expect(try fixture.receiver.store.listMeetingParticipants(meetingID: first.meetingID).map(\.displayName) == shown)
            let snapshots = try #require(try fixture.receiver.store.meetingTransferSnapshot(id: first.meetingID)).participants
            #expect(snapshots.map(\.participant.displayName)
                == ["Dana Example", "Robin Example", "Robin Primary", "Robin Duplicate"])
            #expect(try fixture.receiver.store.searchMeetingPeople(query: "robin.p@example.test").count == 1)
            guard let name else { break }
            _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: name), replaceExisting: true)
        }
    }

    @Test("a bundle carries no Contacts identifier and none of the sender's People identities")
    func bundleCarriesNoSenderIdentities() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let firstID = try makeSenderMeeting(fixture)
        let store = fixture.sender.store
        // A second meeting where the user picked the existing person Robin, as People's "Use Robin" does.
        let secondID = try store.insertMeeting(
            title: "Follow-up", calendarEventID: nil, startTime: Self.end, endTime: Self.end.addingTimeInterval(600),
            rawTranscript: "[14:43:20] You: Next steps.", formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        let robin = try #require(try store.searchMeetingPeople(query: "Robin").first)
        try store.attachMeetingParticipant(meetingID: secondID, participant: robin)
        let senderPeople = try store.searchMeetingPeople(query: "").compactMap(\.personID)
        #expect(senderPeople.count == 2)

        let receiver = fixture.receiverService()
        for (id, name) in [(firstID, "first"), (secondID, "second")] {
            let bundle = try fixture.export(id, into: name)
            let manifest = try String(contentsOf: bundle.appendingPathComponent(MeetingTransfer.manifestFileName), encoding: .utf8)
            #expect(!manifest.contains("contact:"))
            #expect(!manifest.contains("ABCD-1234"))
            for personID in senderPeople { #expect(!manifest.contains(personID)) }
            _ = try receiver.receive(bundleAt: bundle, replaceExisting: false)
        }
        // Robin, picked as the same person in both meetings, is one person on the receiver too.
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "Robin").count == 1)
        #expect(try fixture.receiver.store.searchMeetingPeople(query: "").contains { senderPeople.contains($0.personID ?? "") } == false)
    }

    @Test("a folder move made on the receiver survives every later replace")
    func replaceKeepsReceiverFolderMove() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let archive = try fixture.receiver.store.createFolder(name: "Archive")
        try fixture.receiver.store.moveMeeting(id: first.meetingID, toFolder: archive)

        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: true)
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.folderID == archive)

        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "third"), replaceExisting: true)
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.folderID == archive)

        // The sender files it into a folder of the same name, then moves on: the move made
        // on this Mac still wins.
        let senderArchive = try fixture.sender.store.createFolder(name: "Archive")
        try fixture.sender.store.moveMeeting(id: senderID, toFolder: senderArchive)
        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "fourth"), replaceExisting: true)
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.folderID == archive)

        let followUp = try fixture.sender.store.createFolder(name: "Follow-up")
        try fixture.sender.store.moveMeeting(id: senderID, toFolder: followUp)
        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "fifth"), replaceExisting: true)
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.folderID == archive)
    }

    @Test("an unmoved meeting follows the sender's folder on a replace")
    func replaceFollowsSenderFolder() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let done = try fixture.sender.store.createFolder(name: "Done")
        try fixture.sender.store.moveMeeting(id: senderID, toFolder: done)

        _ = try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: true)

        let receiverDone = try #require(try fixture.receiver.store.listFolders().first { $0.name == "Done" && $0.parentID == nil })
        #expect(try fixture.receiver.store.meeting(id: first.meetingID)?.folderID == receiverDone.id)
    }

    @Test("a replace is refused while the receiver is recording or transcribing that meeting",
          arguments: [MeetingStatus.recording, .processing])
    func replaceRefusedWhileBusy(status: MeetingStatus) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let recording = try #require(try fixture.receiver.store.meeting(id: first.meetingID)?.savedRecordingPath)
        let filesBefore = try fixture.receiverRecordingFiles()
        try fixture.receiver.store.updateMeetingStatus(id: first.meetingID, status: status)
        try fixture.sender.store.updateMeetingTitle(id: senderID, title: "Quarterly planning (final)")

        let busy = MeetingTransferError.meetingBusy(title: "Quarterly planning", receiverName: "Office Mac")
        #expect(throws: busy) {
            try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: true)
        }
        #expect(busy.errorDescription == "“Quarterly planning” is busy on Office Mac: it is recording or being transcribed there. Try again later.")
        let untouched = try #require(try fixture.receiver.store.meeting(id: first.meetingID))
        #expect(untouched.title == "Quarterly planning")
        #expect(untouched.status == status)
        #expect(untouched.savedRecordingPath == recording)
        #expect(try Data(contentsOf: URL(fileURLWithPath: recording)) == Self.recordingBytes)
        #expect(try fixture.receiverRecordingFiles() == filesBefore)
    }

    @Test("a meeting whose recording file is missing is not sent without it")
    func missingRecordingFailsExport() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let recording = try #require(try fixture.sender.store.meeting(id: senderID)?.savedRecordingPath)
        try FileManager.default.removeItem(atPath: recording)

        #expect(throws: MeetingTransferError.recordingMissing(fileName: "2026-09-21T13-33-20_Quarterly-planning.m4a")) {
            try fixture.export(senderID)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.bundleDirectory().appendingPathComponent(MeetingTransfer.manifestFileName).path))
    }

    @Test("a replace from a bundle without a recording keeps the receiver's recording")
    func replaceWithoutRecordingKeepsReceiverRecording() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let receiver = fixture.receiverService()
        let first = try receiver.receive(bundleAt: try fixture.export(senderID, into: "first"), replaceExisting: false)
        let recording = try #require(try fixture.receiver.store.meeting(id: first.meetingID)?.savedRecordingPath)
        try fixture.sender.store.updateMeetingSavedRecordingPath(id: senderID, path: nil)
        try fixture.sender.store.updateMeetingTitle(id: senderID, title: "Quarterly planning (final)")

        let replaced = try receiver.receive(bundleAt: try fixture.export(senderID, into: "second"), replaceExisting: true)

        #expect(replaced.status == .updated)
        let updated = try #require(try fixture.receiver.store.meeting(id: first.meetingID))
        #expect(updated.title == "Quarterly planning (final)")
        #expect(updated.savedRecordingPath == recording)
        #expect(try Data(contentsOf: URL(fileURLWithPath: recording)) == Self.recordingBytes)
    }

    struct InjectedFault: Error {}

    @Test("the origin mapping commits with the meeting, so a retry after a failure never duplicates it")
    func originMappingCommitsWithMeeting() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)
        let bundle = try fixture.export(senderID)

        // Fails after the meeting is written, before the transaction commits.
        var failing = fixture.receiverService()
        failing.beforeCommit = { throw InjectedFault() }
        #expect(throws: InjectedFault.self) { try failing.receive(bundleAt: bundle, replaceExisting: false) }
        #expect(try fixture.receiver.store.recentMeetings(limit: 10).isEmpty)
        #expect(try fixture.receiverRecordingFiles().isEmpty)

        // Fails after the commit, as when the reply never reaches the sender.
        var lostReply = fixture.receiverService()
        lostReply.afterCommit = { throw InjectedFault() }
        #expect(throws: InjectedFault.self) { try lostReply.receive(bundleAt: bundle, replaceExisting: false) }
        let imported = try fixture.receiver.store.recentMeetings(limit: 10)
        #expect(imported.count == 1)
        let localID = try #require(imported.first?.id)

        let retry = try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: false)

        #expect(retry == MeetingTransferReceipt(status: .alreadyReceived, meetingID: localID))
        #expect(try fixture.receiver.store.recentMeetings(limit: 10).count == 1)
        #expect(try fixture.receiver.store.meetingTransferOrigins().map(\.originName) == ["Studio Mac"])
        #expect(try fixture.receiverService().inventory(originInstanceID: fixture.senderIdentity.instanceID) == [senderID])
        #expect(try fixture.receiverRecordingFiles().count == 1)
    }

    @Test("the receiver accepts another app version and refuses another transfer format")
    func refusesOtherFormats() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let senderID = try makeSenderMeeting(fixture)

        let newerApp = try fixture.receiverService().receive(
            bundleAt: try fixture.export(senderID, into: "newer-app", appVersion: "1.2.4-test.1"),
            replaceExisting: false
        )
        #expect(newerApp.status == .created)

        let bundle = try fixture.export(senderID)
        let manifestURL = bundle.appendingPathComponent(MeetingTransfer.manifestFileName)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        json["formatVersion"] = MeetingTransfer.formatVersion + 1
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        #expect(throws: MeetingTransferError.incompatibleFormat(receiver: MeetingTransfer.formatVersion, sender: MeetingTransfer.formatVersion + 1)) {
            try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: true)
        }
        #expect(try fixture.receiver.store.meeting(id: newerApp.meetingID)?.title == "Quarterly planning")
        #expect(try fixture.receiver.store.recentMeetings(limit: 10).count == 1)
    }

    @Test("a damaged recording is refused and nothing is imported")
    func refusesDamagedRecording() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let bundle = try fixture.export(try makeSenderMeeting(fixture))
        var bytes = Self.recordingBytes
        bytes[10] ^= 0xFF
        try bytes.write(to: bundle.appendingPathComponent("recording.m4a"))

        #expect(throws: MeetingTransferError.recordingMismatch) {
            try fixture.receiverService().receive(bundleAt: bundle, replaceExisting: false)
        }
        #expect(try fixture.receiver.store.recentMeetings(limit: 10).isEmpty)
    }

    @Test("a meeting deleted on the receiver leaves its inventory and arrives as new when sent again")
    func deletedOnReceiver() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let keptID = try makeSenderMeeting(fixture)
        let deletedID = try fixture.sender.store.insertMeeting(
            title: "Standup", calendarEventID: nil, startTime: Self.start, endTime: Self.end,
            rawTranscript: "[14:13:20] You: Hi.", formattedNotes: "", micAudioPath: nil, systemAudioPath: nil
        )
        let receiver = fixture.receiverService()
        _ = try receiver.receive(bundleAt: try fixture.export(keptID, into: "kept"), replaceExisting: false)
        let gone = try receiver.receive(bundleAt: try fixture.export(deletedID, into: "gone"), replaceExisting: false)
        #expect(try receiver.inventory(originInstanceID: fixture.senderIdentity.instanceID).sorted() == [keptID, deletedID].sorted())

        try fixture.receiver.store.deleteMeeting(id: gone.meetingID)

        #expect(try receiver.inventory(originInstanceID: fixture.senderIdentity.instanceID) == [keptID])
        #expect(try receiver.inventory(originInstanceID: "another-install").isEmpty)
        let again = try receiver.receive(bundleAt: try fixture.export(deletedID, into: "again"), replaceExisting: false)
        #expect(again.status == .created)
        #expect(again.meetingID != gone.meetingID)
    }

    @Test("reconciling with one remote drops only the meetings that remote no longer has")
    func reconcileSentLedger() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ledger = MeetingTransferSentLedger(supportDirectory: fixture.sender.supportDirectory)
        try ledger.recordSent(meetingID: 1, remoteID: "office", remoteMeetingID: 11)
        try ledger.recordSent(meetingID: 2, remoteID: "office", remoteMeetingID: 12)
        try ledger.recordSent(meetingID: 2, remoteID: "home", remoteMeetingID: 7)

        let snapshot = try await ledger.reconcile(remoteID: "office", fetchingInventory: { [1] })

        #expect(snapshot.remotesByMeeting == [1: ["office"], 2: ["home"]])
        #expect(try MeetingTransferSentLedger(supportDirectory: fixture.sender.supportDirectory).snapshot().remotesByMeeting
            == [1: ["office"], 2: ["home"]])
    }

    @Test("a send that completes while an inventory is on its way keeps its receipt")
    func reconcileKeepsSendCompletedInFlight() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let ledger = MeetingTransferSentLedger(supportDirectory: fixture.sender.supportDirectory)
        try ledger.recordSent(meetingID: 1, remoteID: "office", remoteMeetingID: 11)
        try ledger.recordSent(meetingID: 3, remoteID: "office", remoteMeetingID: 13)

        // The inventory was taken before meeting 2 arrived, and meeting 3 was deleted there.
        let snapshot = try await ledger.reconcile(remoteID: "office", fetchingInventory: {
            try ledger.recordSent(meetingID: 2, remoteID: "office", remoteMeetingID: 12)
            return [1]
        })

        #expect(snapshot.remotesByMeeting == [1: ["office"], 2: ["office"]])
    }

    @Test("this install keeps one id, and its name defaults to the computer name")
    func settingsIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = MeetingTransferSettingsStore(supportDirectory: fixture.receiver.supportDirectory)
        let first = try store.load()
        #expect(try store.load().instanceID == first.instanceID)
        #expect(first.identity(computerName: "Kitchen iMac").name == "Kitchen iMac")

        let renamed = try store.update { $0.deviceName = "  Office  " }
        #expect(renamed.identity(computerName: "Kitchen iMac") == MeetingTransferIdentity(instanceID: first.instanceID, name: "Office"))
    }

    @Test("a send to several remotes sets aside, per remote, only the meetings that remote already has")
    func planPerRemote() {
        let batches = MeetingTransferSendBatch.plan(
            meetingIDs: [3, 1, 2, 1],
            remoteIDs: ["office", "home"],
            sentRemotesByMeeting: [1: ["office"], 2: ["office", "home"]]
        )
        #expect(batches == [
            MeetingTransferSendBatch(remoteID: "office", newMeetingIDs: [3], alreadySentMeetingIDs: [1, 2]),
            MeetingTransferSendBatch(remoteID: "home", newMeetingIDs: [3, 1], alreadySentMeetingIDs: [2]),
        ])
    }

    // MARK: - ssh transport

    /// A stand-in for /usr/bin/ssh that records its arguments and runs the remote command
    /// locally, and a stand-in muesli-cli that keeps what it was given.
    struct FakeRemote {
        let directory: URL
        let ssh: URL
        let cli: URL

        init(root: URL, sshExit: (status: Int32, stderr: String)? = nil, cliReply: String, cliStatus: Int32 = 0) throws {
            directory = root.appendingPathComponent("fake-remote", isDirectory: true)
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("received"), withIntermediateDirectories: true)
            ssh = directory.appendingPathComponent("ssh")
            cli = directory.appendingPathComponent("muesli-cli")
            let sshBody: String
            if let sshExit {
                sshBody = "echo '\(sshExit.stderr)' >&2\nexit \(sshExit.status)"
            } else {
                sshBody = "for last; do :; done\nexec /bin/sh -c \"$last\""
            }
            try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(directory.path)/ssh-args.txt'\n\(sshBody)\n"
                .write(to: ssh, atomically: true, encoding: .utf8)
            try """
            #!/bin/sh
            echo "$@" > '\(directory.path)/cli-args.txt'
            if [ "$2" = receive ]; then cp -R "$3/." '\(directory.path)/received/'; fi
            cat <<'JSON'
            \(cliReply)
            JSON
            exit \(cliStatus)
            """.write(to: cli, atomically: true, encoding: .utf8)
            for url in [ssh, cli] {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }

        func client(_ destination: String = "alex@studio.example:2222", cliCandidates: [String]? = nil) throws -> MeetingTransferRemoteClient {
            MeetingTransferRemoteClient(
                destination: try MeetingTransferSSHDestination(parsing: destination),
                sshExecutable: ssh.path,
                cliCandidates: cliCandidates ?? ["/nonexistent/muesli-cli", cli.path]
            )
        }

        func text(_ name: String) throws -> String {
            try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        }
    }

    final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []
        func append(_ value: Double) { lock.withLock { values.append(value) } }
        var all: [Double] { lock.withLock { values } }
    }

    @Test("a send streams the bundle over ssh into the remote muesli-cli and returns its receipt")
    func sendOverSSH() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let bundle = try fixture.export(try makeSenderMeeting(fixture))
        let remote = try FakeRemote(
            root: fixture.root,
            cliReply: #"{"ok": true, "command": "muesli-cli transfer receive", "data": {"status": "updated", "meetingID": 42}, "meta": {}}"#
        )
        let progress = ProgressLog()

        let receipt = try await remote.client().send(bundle: bundle, replaceExisting: true) { progress.append($0) }

        #expect(receipt == MeetingTransferReceipt(status: .updated, meetingID: 42))
        let sshArguments = try remote.text("ssh-args.txt").split(separator: "\n").map(String.init)
        #expect(Array(sshArguments.prefix(12)) == [
            "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4", "-p", "2222", "alex@studio.example",
        ])
        #expect(try remote.text("cli-args.txt").hasPrefix("transfer receive "))
        #expect(try remote.text("cli-args.txt").hasSuffix(" --replace\n"))
        let received = remote.directory.appendingPathComponent("received")
        #expect(try Data(contentsOf: received.appendingPathComponent("recording.m4a")) == Self.recordingBytes)
        #expect(try MeetingTransfer.readManifest(in: received).meeting.title == "Quarterly planning")
        #expect(progress.all.first == 0)
        #expect(progress.all.last == 1)
    }

    @Test("remote failures come back as clear errors")
    func remoteFailures() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }

        let refusing = try FakeRemote(
            root: fixture.root.appendingPathComponent("refusing"),
            cliReply: #"{"ok": false, "command": "x", "error": {"code": "incompatible_format", "message": "Update muesli so both Macs use the same transfer format."}, "meta": {}}"#,
            cliStatus: 4
        )
        await #expect(throws: MeetingTransferRemoteError.remote(code: "incompatible_format", message: "Update muesli so both Macs use the same transfer format.")) {
            try await refusing.client().inventory(originInstanceID: fixture.senderIdentity.instanceID)
        }

        await #expect(throws: MeetingTransferRemoteError.muesliNotInstalled) {
            try await refusing.client(cliCandidates: ["/nonexistent/muesli-cli"]).hello()
        }

        let unreachable = try FakeRemote(
            root: fixture.root.appendingPathComponent("unreachable"),
            sshExit: (255, "Host key verification failed."),
            cliReply: "{}"
        )
        do {
            _ = try await unreachable.client("studio").hello()
            Issue.record("expected a connection failure")
        } catch let error as MeetingTransferRemoteError {
            #expect(error == .connectionFailed("Host key verification failed."))
            #expect(error.recoverySuggestion?.contains("trust the other Mac's host key") == true)
        }
    }

    @Test("ssh destinations accept aliases and user@host[:port] and refuse anything else",
          arguments: [
            ("studio", "studio", nil),
            ("alex@studio.local", "alex@studio.local", nil),
            ("alex@192.168.1.20:2222", "alex@192.168.1.20", 2222),
            ("  studio:22 ", "studio", 22),
          ] as [(String, String, Int?)])
    func parsesDestinations(raw: String, target: String, port: Int?) throws {
        let destination = try MeetingTransferSSHDestination(parsing: raw)
        #expect(destination.target == target)
        #expect(destination.port == port)
    }

    @Test("invalid ssh destinations are refused",
          arguments: ["", "-oProxyCommand=evil", "studio:0", "studio:http", "a b", "alex@", "@studio", "host;rm"])
    func refusesDestinations(raw: String) {
        #expect(throws: MeetingTransferRemoteError.self) { try MeetingTransferSSHDestination(parsing: raw) }
    }
}
