import CoreTransferable
import Foundation
import WhimCore

/// A Note's audio for the share sheet. The file is prepared only when a destination asks for it.
public struct SharedAudio: Transferable, Sendable {
    public let title: String
    public let fileName: String
    private let noteID: NoteID
    private let client: any WhimClient

    init(note: NoteDetailProjection, noteID: NoteID, client: any WhimClient) {
        title = note.title
        fileName = Self.fileName(title: note.title, createdAt: note.createdAt)
        self.noteID = noteID
        self.client = client
    }

    public func file() async throws -> URL { try await client.shareableAudio(noteID: noteID, fileName: fileName) }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Audio) { SentTransferredFile(try await $0.file()) }
            .suggestedFileName { $0.fileName }
    }

    /// The title without characters that file systems reject, or the recording date if nothing is left.
    static func fileName(title: String, createdAt: Date, timeZone: TimeZone = .current) -> String {
        // `.controlCharacters` would also match the joiners inside emoji.
        let cleaned = String(String.UnicodeScalarView(title.unicodeScalars.map {
            $0.properties.generalCategory == .control || "/\\:*?\"<>|".unicodeScalars.contains($0) ? "-" : $0
        }))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // A leading dot would hide the file.
        let edges = CharacterSet(charactersIn: ".- ")
        var name = ""
        for character in cleaned.trimmingCharacters(in: edges).prefix(80) {
            // File systems count bytes, and one emoji can take more than twenty.
            guard name.utf8.count + String(character).utf8.count <= 200 else { break }
            name.append(character)
        }
        name = name.trimmingCharacters(in: edges)
        if name.isEmpty {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "yyyy-MM-dd HH-mm"
            name = "Recording " + formatter.string(from: createdAt)
        }
        return name + ".m4a"
    }
}
