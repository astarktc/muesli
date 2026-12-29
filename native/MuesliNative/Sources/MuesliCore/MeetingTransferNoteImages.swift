import Foundation

/// The images pasted into a meeting's notes, as Send carries them. The notes refer to each by a
/// UUID (`![Image](muesli-note-image:<UUID>)`) and the app keeps the file in `Meeting Note
/// Images/` under that UUID (`MeetingNoteImages` in the app), so a copy under the same name is
/// all the receiver needs.
enum MeetingTransferNoteImages {
    static let folderName = "Meeting Note Images"

    /// Copies every image the meeting's notes show into the bundle. One whose file is gone is left
    /// out: the notes show it as unavailable on this Mac too.
    static func export(
        shownIn meeting: MeetingTransferManifest.Meeting, from supportDirectory: URL, into bundle: URL
    ) throws -> [MeetingTransferManifest.NoteImage] {
        let folder = supportDirectory.appendingPathComponent(folderName, isDirectory: true)
        let notes = [meeting.manualNotes, meeting.formattedNotes, meeting.previousNotes ?? ""].joined(separator: "\n")
        return try identifiers(in: notes).compactMap { id in
            guard let fileName = ["\(id).image", "\(id).jpg"].first(where: {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }) else { return nil }
            let copy = bundle.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: folder.appendingPathComponent(fileName), to: copy)
            return .init(fileName: fileName, byteCount: try MeetingTransfer.fileSize(copy), sha256: try MeetingTransfer.sha256Hex(of: copy))
        }
    }

    /// Checks every bundled image, then puts the ones this Mac lacks where the notes look for them.
    /// An image never changes under its UUID, so one already here is kept while it is intact and
    /// replaced when it is not.
    static func place(_ images: [MeetingTransferManifest.NoteImage], from bundle: URL, into supportDirectory: URL) throws {
        guard !images.isEmpty else { return }
        for image in images {
            guard isImageFileName(image.fileName) else {
                throw MeetingTransferError.invalidBundle("a note image has an unexpected file name.")
            }
            let source = bundle.appendingPathComponent(image.fileName)
            guard FileManager.default.fileExists(atPath: source.path),
                  try MeetingTransfer.fileSize(source) == image.byteCount,
                  try MeetingTransfer.sha256Hex(of: source) == image.sha256 else {
                throw MeetingTransferError.noteImageMismatch
            }
        }
        let folder = supportDirectory.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for image in images {
            let destination = folder.appendingPathComponent(image.fileName)
            if (try? MeetingTransfer.sha256Hex(of: destination)) == image.sha256 { continue }
            // Written beside its place and renamed into it, so an interrupted copy is never found there.
            try Data(contentsOf: bundle.appendingPathComponent(image.fileName)).write(to: destination, options: .atomic)
        }
    }

    /// The UUIDs the notes show, as the app writes them into file names, once each.
    private static func identifiers(in notes: String) -> [String] {
        var seen = Set<String>()
        return notes.matches(of: #/!\[Image\]\(muesli-note-image:([0-9A-Fa-f-]{36})(?:\?width=[0-9]{1,4})?\)/#).compactMap { match in
            guard let id = UUID(uuidString: String(match.1))?.uuidString, seen.insert(id).inserted else { return nil }
            return id
        }
    }

    private static func isImageFileName(_ name: String) -> Bool {
        let url = URL(fileURLWithPath: name)
        return !name.contains("/") && ["image", "jpg"].contains(url.pathExtension)
            && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
    }
}
