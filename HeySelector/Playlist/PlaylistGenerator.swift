import Foundation
import Observation
import SwiftData

/// Turns a prompt into a saved local playlist, as a visible conversation:
/// the selector says what it understood, researches, picks, finds songs in Apple Music,
/// then comments on its selections.
@MainActor
@Observable
final class PlaylistGenerator {
    enum Stage: Int, Comparable {
        case understanding, searching, picking, matching, done

        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    /// What the user asked for this run (nil when nothing has been asked yet).
    private(set) var request: String?
    private(set) var stage: Stage = .understanding
    private(set) var isRunning = false
    /// The selector's opening read on the request, streamed as it's written.
    private(set) var understanding = ""
    private(set) var searched = false
    private(set) var matched = (done: 0, total: 0)
    /// The finished crate, with its commentary (selectorMessage) and sources.
    private(set) var result: Playlist?
    /// A conversational answer when the request wasn't for music to play.
    private(set) var reply: String?
    private(set) var error: String?
    /// Web searches run so far, by query.
    private(set) var searches: [String] = []
    @ObservationIgnored private var startedAt = Date()

    var isBusy: Bool { isRunning }

    func reset() {
        request = nil
        understanding = ""
        result = nil
        reply = nil
        error = nil
        searched = false
        searches = []
    }

    func generate(prompt: String, auth: ChatGPTAuth, music: MusicService, context: ModelContext) async -> Playlist? {
        reset()
        request = prompt
        stage = .understanding
        startedAt = Date()
        isRunning = true
        defer { isRunning = false }
        do {
            if auth.selectedModel == nil { await auth.loadModels() }
            guard let model = auth.selectedModel else {
                throw AppError("No ChatGPT model is available for this account.")
            }
            let (output, usedSearch) = try await ResponsesClient(auth: auth).createWithWebSearch(
                model: model,
                instructions: SelectorPrompt.instructions,
                input: [["role": "user", "content": prompt]],
                tools: [SelectorPrompt.createPlaylistTool]
            ) { event in
                switch event {
                case .text(let text):
                    if self.stage == .understanding { self.understanding = text }
                case .searching:
                    self.searched = true
                    if self.stage < .searching { self.stage = .searching }
                case .searched(let query):
                    self.searched = true
                    if !query.isEmpty && !self.searches.contains(query) { self.searches.append(query) }
                case .callingTool:
                    self.stage = .picking
                }
            }
            guard let call = output.calls.first(where: { $0.name == "create_playlist" }) else {
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                reply = text.isEmpty ? "I didn't catch that. What do you want to hear?" : text
                understanding = ""
                stage = .done
                return nil
            }
            stage = .picking
            let proposal = try JSONDecoder().decode(SelectorPrompt.Proposal.self, from: Data(call.arguments.utf8))
            guard !proposal.tracks.isEmpty else { throw AppError("ChatGPT didn't suggest any songs. Try rephrasing.") }

            let playlist = Playlist(name: proposal.name, summary: proposal.description,
                                    originalPrompt: prompt, selectorMessage: proposal.message)
            playlist.understanding = understanding.trimmingCharacters(in: .whitespacesAndNewlines)
            playlist.usedWebSearch = usedSearch
            var sources = output.citations
            for cited in proposal.sources {
                if let source = Source(title: cited.title, url: cited.url), !sources.contains(where: { $0.url == source.url }) {
                    sources.append(source)
                }
            }
            playlist.sources = sources
            context.insert(playlist)
            for (index, track) in proposal.tracks.enumerated() {
                let entry = PlaylistEntry(position: index, artist: track.artist,
                                          title: track.title, versionNote: track.version_note)
                if (40...250).contains(track.bpm) { entry.bpm = track.bpm }
                entry.energy = min(max(track.energy, 0), 1)
                context.insert(entry)
                entry.playlist = playlist
            }
            try? context.save()

            let entries = playlist.orderedEntries
            stage = .matching
            matched = (0, entries.count)
            await music.resolve(entries) { done in
                self.matched = (done, entries.count)
            }
            let leftOut = entries.filter { $0.resolution == .notFound }.map { "\($0.artist) — \($0.title)" }
            playlist.workLog = WorkLog(seconds: Date().timeIntervalSince(startedAt), searches: searches,
                                       picked: entries.count,
                                       found: entries.filter { $0.resolution == .matched }.count,
                                       leftOut: leftOut, sources: playlist.sources)
            playlist.removeNotFound(in: context)
            playlist.updatedAt = Date()
            try? context.save()
            result = playlist
            stage = .done
            return playlist
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }
}
