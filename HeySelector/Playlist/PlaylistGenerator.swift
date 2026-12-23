import Foundation
import Observation
import SwiftData

/// The selector agent. One turn of a saved conversation (home or a crate's), typed or spoken:
/// it sends the thread so far plus what it remembers about the user, lets the model look things
/// up (web search, past conversations) and save notes, then makes or changes a crate, or just talks.
/// Everything said is saved to the thread, so the conversation survives relaunches.
@MainActor
@Observable
final class PlaylistGenerator {
    enum Stage: Int, Comparable {
        case understanding, searching, picking, matching, done

        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    /// What a turn produced, for voice to say and act on.
    struct Outcome {
        /// The selector's opening read (already shown, and already spoken in voice).
        var understanding = ""
        /// Its reply or commentary on what it did.
        var reply = ""
        /// A new crate it made.
        var made: Playlist?
        /// The crate in focus, if it changed it.
        var edited: Playlist?
    }

    // Live state for the turn in progress. Once the turn is saved, the thread shows it instead.
    /// What the user asked this turn (nil when idle).
    private(set) var request: String?
    private(set) var stage: Stage = .understanding
    private(set) var isRunning = false
    /// The selector's opening read on the request, streamed as it's written.
    private(set) var understanding = ""
    private(set) var searched = false
    private(set) var matched = (done: 0, total: 0)
    private(set) var error: String?
    /// Web searches run so far, by query.
    private(set) var searches: [String] = []
    /// Messages saved by this generator, which type themselves on when first shown.
    private(set) var fresh: Set<UUID> = []
    @ObservationIgnored private var startedAt = Date()
    /// Spoken updates for voice mode during the current turn (nil for typed turns).
    @ObservationIgnored private var voice: ((VoiceUpdate) -> Void)?
    @ObservationIgnored private var cued: Set<VoiceCue> = []

    var isBusy: Bool { isRunning }

    /// Turns running in any generator (home's and every crate's). Clearing chat history waits
    /// for this to reach zero, so no turn saves into a thread that was just deleted.
    static var anyBusy: Bool { TurnCounter.shared.count > 0 }
    private static var turnsInProgress: Int {
        get { TurnCounter.shared.count }
        set { TurnCounter.shared.count = newValue }
    }

    /// Runs one turn in `thread`. `focus` is the crate the conversation can change.
    /// `onVoice` gets the selector's opening read as soon as work begins, then short cues as it
    /// searches, picks and matches, so voice mode keeps talking instead of going quiet.
    @discardableResult
    func send(_ text: String, in thread: ChatThread, focus: Playlist?, auth: ChatGPTAuth, music: MusicService,
              context: ModelContext, onVoice: ((VoiceUpdate) -> Void)? = nil) async -> Outcome? {
        guard !isRunning else { return nil }
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }

        let (history, sentIDs) = thread.history(in: context)
        let asked = thread.append(.user, prompt, in: context)
        try? context.save()
        // What the model already has this turn; `recall` searches everything else.
        let inContext = sentIDs.union([asked.id])

        request = prompt
        understanding = ""
        error = nil
        searched = false
        searches = []
        matched = (0, 0)
        stage = .understanding
        startedAt = Date()
        voice = onVoice
        cued = []
        isRunning = true
        Self.turnsInProgress += 1
        defer {
            Self.turnsInProgress -= 1
            isRunning = false
            request = nil
            understanding = ""
            voice = nil
        }

        do {
            if auth.selectedModel == nil { await auth.loadModels() }
            guard let model = auth.selectedModel else {
                throw AppError("No ChatGPT model is available for this account.")
            }
            let instructions = SelectorPrompt.instructions(
                memory: MemoryNote.all(in: context).map(\.text),
                recentCrates: recentCrates(in: context),
                focus: focus)
            var tools = [SelectorPrompt.createPlaylistTool, SelectorPrompt.rememberTool,
                         SelectorPrompt.forgetTool, SelectorPrompt.recallTool]
            if focus != nil { tools.append(SelectorPrompt.updateCrateTool) }

            var input = history + [["role": "user", "content": prompt]]
            var said = ""
            var citations: [Source] = []
            var usedSearch = false
            var searchAllowed = true
            var told = false
            var ending: ResponsesClient.FunctionCall?
            let client = ResponsesClient(auth: auth)

            // Memory and recall run here and go back to the model; making or changing a crate ends the turn.
            for _ in 0..<4 {
                let prior = said
                let onEvent: (ResponsesClient.Event) -> Void = { event in
                    switch event {
                    case .text(let text):
                        if self.stage == .understanding { self.understanding = Self.join(prior, text) }
                    case .searching:
                        self.searched = true
                        self.tell(&told)
                        self.cue(.lookingUp)
                        if self.stage < .searching { self.stage = .searching }
                    case .searched(let query):
                        self.searched = true
                        if !query.isEmpty && !self.searches.contains(query) { self.searches.append(query) }
                    case .callingTool(let name):
                        if name == "create_playlist" || name == "update_crate" {
                            self.tell(&told)
                            self.cue(name == "create_playlist" ? .pulling : .reworking)
                            self.stage = .picking
                        } else if name == "recall" {
                            self.tell(&told)
                            self.cue(.recalling)
                        }
                    }
                }
                let output: ResponsesClient.Output
                if searchAllowed {
                    let result = try await client.createWithWebSearch(model: model, instructions: instructions,
                                                                      input: input, tools: tools, onEvent: onEvent)
                    output = result.output
                    searchAllowed = result.searched
                    usedSearch = usedSearch || result.searched
                } else {
                    output = try await client.create(model: model, instructions: instructions, input: input,
                                                     tools: tools, onEvent: onEvent)
                }
                said = Self.join(said, output.text)
                citations += output.citations.filter { cited in !citations.contains { $0.url == cited.url } }

                ending = output.calls.first { $0.name == "create_playlist" || $0.name == "update_crate" }
                let local = output.calls.filter { ["remember", "forget", "recall"].contains($0.name) }
                guard !local.isEmpty, ending == nil else {
                    // Notes saved alongside a crate still count.
                    for call in local { _ = runLocal(call, inContext: inContext, context: context) }
                    break
                }
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { input.append(["role": "assistant", "content": text]) }
                for call in local {
                    input.append(call.inputItem)
                    input.append(call.output(runLocal(call, inContext: inContext, context: context)))
                }
            }

            let opening = said.trimmingCharacters(in: .whitespacesAndNewlines)
            var outcome = Outcome()

            if let call = ending, call.name == "create_playlist" {
                let proposal = try JSONDecoder().decode(SelectorPrompt.Proposal.self, from: Data(call.arguments.utf8))
                guard !proposal.tracks.isEmpty else { throw AppError("ChatGPT didn't suggest any songs. Try rephrasing.") }
                let crate = await make(proposal, request: prompt, understanding: opening, citations: citations,
                                       usedSearch: usedSearch, music: music, context: context)
                if !opening.isEmpty { save(.selector, opening, in: thread, context: context, animate: false) }
                if let log = crate.workLog { save(.selector, "", workLog: log, in: thread, context: context, animate: false) }
                save(.selector, proposal.message, sources: crate.sources, crateID: crate.id, in: thread, context: context)
                outcome = Outcome(understanding: opening, reply: proposal.message, made: crate)
            } else if let call = ending, call.name == "update_crate", let focus {
                let edit = try JSONDecoder().decode(SelectorPrompt.Edit.self, from: Data(call.arguments.utf8))
                // An empty tracklist never empties the crate (there's no undo); at most it renames it.
                guard !edit.tracks.isEmpty || !edit.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AppError("ChatGPT didn't say what to change. Try rephrasing.")
                }
                await apply(edit, to: focus, music: music, context: context)
                if !opening.isEmpty { save(.selector, opening, in: thread, context: context, animate: false) }
                save(.selector, edit.message, sources: citations, crateID: thread.crateID == nil ? focus.id : nil,
                     in: thread, context: context)
                outcome = Outcome(understanding: opening, reply: edit.message, edited: focus)
            } else {
                let reply = opening.isEmpty ? "Hmm, I lost the thread. Say that again?" : opening
                save(.selector, reply, sources: citations, in: thread, context: context)
                outcome = Outcome(reply: reply)
            }
            try? context.save()
            stage = .done
            return outcome
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    // MARK: - Tools that run on the phone

    private func runLocal(_ call: ResponsesClient.FunctionCall, inContext: Set<UUID>, context: ModelContext) -> String {
        let data = Data(call.arguments.utf8)
        switch call.name {
        case "remember":
            guard let note = try? JSONDecoder().decode(SelectorPrompt.Note.self, from: data) else { return "Bad arguments." }
            return MemoryNote.remember(note.note, in: context)
        case "forget":
            guard let note = try? JSONDecoder().decode(SelectorPrompt.Note.self, from: data) else { return "Bad arguments." }
            return MemoryNote.forget(note.note, in: context)
        case "recall":
            guard let query = try? JSONDecoder().decode(SelectorPrompt.Query.self, from: data) else { return "Bad arguments." }
            return Recall.search(query.query, excluding: inContext, in: context)
        default:
            return "Unknown tool."
        }
    }

    /// Hands voice mode the opening read, once per turn.
    private func tell(_ told: inout Bool) {
        guard !told else { return }
        told = true
        let text = understanding.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { voice?(.opening(text)) }
    }

    /// A short spoken status update, at most once per kind per turn.
    private func cue(_ cue: VoiceCue) {
        guard voice != nil, cued.insert(cue).inserted else { return }
        voice?(.cue(cue))
    }

    // MARK: - Saving

    private func save(_ role: ChatMessage.Role, _ text: String, sources: [Source] = [], workLog: WorkLog? = nil,
                      crateID: UUID? = nil, in thread: ChatThread, context: ModelContext, animate: Bool = true) {
        let message = thread.append(role, text, sources: sources, workLog: workLog, crateID: crateID, in: context)
        if animate { fresh.insert(message.id) }
    }

    private func recentCrates(in context: ModelContext) -> [Playlist] {
        var descriptor = FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = 15
        return (try? context.fetch(descriptor)) ?? []
    }

    private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    // MARK: - Crates

    private func make(_ proposal: SelectorPrompt.Proposal, request: String, understanding: String,
                      citations: [Source], usedSearch: Bool, music: MusicService,
                      context: ModelContext) async -> Playlist {
        let playlist = Playlist(name: proposal.name, summary: proposal.description,
                                originalPrompt: request, selectorMessage: proposal.message)
        playlist.understanding = understanding
        playlist.usedWebSearch = usedSearch
        var sources = citations
        for cited in proposal.sources {
            if let source = Source(title: cited.title, url: cited.url), !sources.contains(where: { $0.url == source.url }) {
                sources.append(source)
            }
        }
        playlist.sources = sources
        context.insert(playlist)
        for (index, track) in proposal.tracks.enumerated() {
            context.insert(Self.entry(track, at: index, in: playlist))
        }
        try? context.save()

        let entries = playlist.orderedEntries
        cue(.matching)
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
        return playlist
    }

    /// Applies the new tracklist. Songs already in the crate keep their Apple Music match.
    /// An empty tracklist leaves the songs alone (a rename only), so a bad call can't wipe the crate.
    private func apply(_ edit: SelectorPrompt.Edit, to playlist: Playlist, music: MusicService,
                       context: ModelContext) async {
        var existing = edit.tracks.isEmpty ? [] : playlist.orderedEntries
        var added: [PlaylistEntry] = []
        for (index, track) in edit.tracks.enumerated() {
            let key = MusicService.normalize(track.artist) + "|" + MusicService.normalize(track.title)
            if let i = existing.firstIndex(where: { entry in
                [(entry.artist, entry.title), (entry.matchedArtist ?? "", entry.matchedTitle ?? "")].contains { artist, title in
                    MusicService.normalize(artist) + "|" + MusicService.normalize(title) == key
                }
            }) {
                existing.remove(at: i).position = index
            } else {
                let entry = Self.entry(track, at: index, in: playlist)
                entry.origin = "chat"
                context.insert(entry)
                added.append(entry)
            }
        }
        for leftover in existing { context.delete(leftover) }
        let name = edit.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { playlist.name = name }
        try? context.save()
        if !added.isEmpty {
            cue(.matching)
            stage = .matching
            matched = (0, added.count)
            await music.resolve(added) { done in self.matched = (done, added.count) }
        }
        playlist.removeNotFound(in: context)
        playlist.updatedAt = Date()
        try? context.save()
    }

    private static func entry(_ track: SelectorPrompt.Proposal.Track, at index: Int, in playlist: Playlist) -> PlaylistEntry {
        let entry = PlaylistEntry(position: index, artist: track.artist, title: track.title,
                                  versionNote: track.version_note)
        if (40...250).contains(track.bpm) { entry.bpm = track.bpm }
        entry.energy = min(max(track.energy, 0), 1)
        entry.playlist = playlist
        return entry
    }
}

/// Shared, observed count behind `PlaylistGenerator.anyBusy`, so views update when it changes.
@MainActor
@Observable
private final class TurnCounter {
    static let shared = TurnCounter()
    var count = 0
}
