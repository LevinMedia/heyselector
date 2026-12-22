import Foundation
import SwiftData

/// The canonical, local playlist. Apple Music only holds resolved recordings and optional exports.
/// Properties have defaults so the schema stays CloudKit-compatible for later iCloud sync.
@Model
final class Playlist {
    var id: UUID = UUID()
    var name: String = ""
    var summary: String = ""
    var originalPrompt: String = ""
    /// The selector's commentary on its picks, written after research.
    var selectorMessage: String = ""
    /// The selector's opening read on the request, before it researched.
    var understanding: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// The work log, as JSON (see `workLog`).
    var workLogJSON: String = ""
    /// Web sources the selector used, as JSON (see `sources`).
    var sourcesJSON: String = ""
    /// False when web search wasn't available, so picks came from the model's own knowledge.
    var usedWebSearch: Bool = false
    @Relationship(deleteRule: .cascade, inverse: \PlaylistEntry.playlist)
    var entries: [PlaylistEntry]? = []

    init(name: String, summary: String, originalPrompt: String, selectorMessage: String) {
        self.name = name
        self.summary = summary
        self.originalPrompt = originalPrompt
        self.selectorMessage = selectorMessage
    }

    var workLog: WorkLog? {
        get { try? JSONDecoder().decode(WorkLog.self, from: Data(workLogJSON.utf8)) }
        set { workLogJSON = newValue.flatMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) } ?? "" }
    }

    var sources: [Source] {
        get { (try? JSONDecoder().decode([Source].self, from: Data(sourcesJSON.utf8))) ?? [] }
        set { sourcesJSON = (try? String(decoding: JSONEncoder().encode(newValue), as: UTF8.self)) ?? "" }
    }

    /// Drops songs Apple Music doesn't have and closes the gaps. Songs whose search failed
    /// (a network or setup error) stay, since retrying may find them.
    func removeNotFound(in context: ModelContext) {
        for entry in orderedEntries where entry.resolution == .notFound { context.delete(entry) }
        for (index, entry) in orderedEntries.filter({ $0.resolution != .notFound }).enumerated() {
            entry.position = index
        }
    }

    var orderedEntries: [PlaylistEntry] {
        (entries ?? []).sorted { $0.position < $1.position }
    }
}

/// The intended song (artist + title), plus its Apple Music resolution when one was found.
@Model
final class PlaylistEntry {
    enum Resolution: String {
        /// `failed` means the catalog search itself errored, so the song may still exist.
        case pending, matched, notFound, failed
    }

    var id: UUID = UUID()
    var position: Int = 0
    var artist: String = ""
    var title: String = ""
    var versionNote: String = ""
    var origin: String = "generated"
    var resolutionRaw: String = Resolution.pending.rawValue
    var appleMusicID: String?
    var matchedTitle: String?
    var matchedArtist: String?
    var durationSeconds: Double?
    /// Tempo and energy (0...1) from the agent, used to keep the visualizer on the beat.
    var bpm: Double?
    var energy: Double?
    var playlist: Playlist?

    init(position: Int, artist: String, title: String, versionNote: String) {
        self.position = position
        self.artist = artist
        self.title = title
        self.versionNote = versionNote
    }

    var resolution: Resolution {
        get { Resolution(rawValue: resolutionRaw) ?? .pending }
        set { resolutionRaw = newValue.rawValue }
    }
}
