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
    /// One thing the selector did while working, for hands-free mode's readout.
    struct StatusLine: Equatable {
        enum Kind: Equatable { case thought, search, name, note, pick, found, missing }
        var kind: Kind
        var text: String
    }

    /// Progress for voice mode: the chat's title and lines, plus the instrument label and full record.
    struct StatusReport {
        var title: String
        var label: String
        var counter: String?
        var lines: [StatusLine]
        var detail: [String]
    }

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
    /// Songs picked so far ("Artist — Title"), read from the tracklist as the model writes it.
    private(set) var picked: [String] = []
    /// The newest heading of the model's reasoning summary ("Weighing deep cuts against classics").
    private(set) var thought: String?
    /// The tracklist call's arguments as written so far (partial JSON), for its name and commentary.
    @ObservationIgnored private var toolDraft = ""
    /// Songs checked in Apple Music so far, and whether each was found.
    private(set) var checked: [(song: String, found: Bool)] = []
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
        picked = []
        checked = []
        thought = nil
        toolDraft = ""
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
            let began = Date()
            var firstWords = false

            // Memory and recall run here and go back to the model; making or changing a crate ends the turn.
            for pass in 0..<4 {
                turnLog(String(format: "pass %d at %.1fs", pass + 1, Date().timeIntervalSince(began)))
                let prior = said
                let onEvent: (ResponsesClient.Event) -> Void = { event in
                    switch event {
                    case .text(let text):
                        if !firstWords {
                            firstWords = true
                            voiceLog(String(format: "first words from the model after %.1f s", Date().timeIntervalSince(began)))
                        }
                        if self.stage == .understanding { self.understanding = Self.join(prior, text) }
                    case .searching:
                        self.searched = true
                        self.tell(&told)
                        self.cue(.lookingUp)
                        if self.stage < .searching { self.stage = .searching }
                        self.reportProgress()
                    case .searched(let query):
                        self.searched = true
                        if !query.isEmpty && !self.searches.contains(query) { self.searches.append(query) }
                        self.reportProgress()
                    case .toolArguments(let json):
                        if self.stage == .picking { self.notePicks(in: json) }
                    case .thinking(let summary):
                        self.noteThought(summary)
                    case .callingTool(let name):
                        if name == "create_playlist" || name == "update_crate" {
                            self.tell(&told)
                            self.cue(name == "create_playlist" ? .pulling : .reworking)
                            self.stage = .picking
                            self.reportProgress()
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
                turnLog("pass \(pass + 1) calls: \(output.calls.map(\.name)); another pass: \(!local.isEmpty && ending == nil)")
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

    // MARK: Progress

    /// The step in progress, for the chat and voice mode. (The selector's read is shown separately.)
    var statusTitle: String {
        switch stage {
        case .understanding, .searching:
            searched ? "Searching the web" : "Thinking"
        case .picking:
            picked.isEmpty ? "Picking tracks" : "Picking tracks (\(picked.count))"
        case .matching, .done:
            "Finding them in Apple Music (\(matched.done) of \(matched.total))"
        }
    }

    /// The step as an instrument readout: a short label and its counter ("PICKING", "12").
    var statusLabel: (label: String, counter: String?) {
        switch stage {
        case .understanding, .searching:
            (searched ? "Searching" : "Thinking", searches.isEmpty ? nil : "\(searches.count)")
        case .picking:
            ("Picking", picked.isEmpty ? nil : "\(picked.count)")
        case .matching, .done:
            ("Matching", "\(matched.done)/\(matched.total)")
        }
    }

    /// Everything the step has done so far, by kind, oldest first: the full record behind
    /// `statusDetail`, for hands-free mode's rolling readout.
    var statusLines: [StatusLine] {
        switch stage {
        case .understanding, .searching:
            return searches.map { StatusLine(kind: .search, text: $0) } + [thought].compactMap { $0.map { StatusLine(kind: .thought, text: $0) } }
        case .picking:
            if picked.isEmpty {
                let name = Self.partialString("name", in: toolDraft).map { StatusLine(kind: .name, text: $0) }
                let note = Self.partialString("message", in: toolDraft).map { StatusLine(kind: .note, text: String($0.suffix(220))) }
                return [thought.map { StatusLine(kind: .thought, text: $0) }, name, note].compactMap { $0 }
            }
            return picked.map { StatusLine(kind: .pick, text: $0) }
        case .matching, .done:
            return checked.map { StatusLine(kind: $0.found ? .found : .missing, text: $0.song) }
        }
    }

    /// What the step is doing right now, newest last: what it's thinking about, the latest searches,
    /// what it's writing before the songs, the picks, or the matches.
    var statusDetail: [String] {
        switch stage {
        case .understanding, .searching:
            return Array((searches.suffix(2).map { "\u{201C}\($0)\u{201D}" } + [thought].compactMap { $0 }).suffix(3))
        case .picking:
            if picked.isEmpty {
                // The name and commentary come before the songs: show them as they're written.
                let name = Self.partialString("name", in: toolDraft).map { "Calling it \u{201C}\($0)\u{201D}" }
                let note = Self.partialString("message", in: toolDraft).flatMap(Self.preview)
                return Array([thought, name, note].compactMap { $0 }.suffix(3))
            }
            return Array(picked.suffix(3))
        case .matching, .done:
            return checked.suffix(3).map { $0.found ? $0.song : "\($0.song) (not on Apple Music)" }
        }
    }

    /// Reads finished "artist"/"title" pairs out of the tracklist JSON while it's still being written.
    private func notePicks(in json: String) {
        func snapshot(_ draft: String) -> (name: String?, chunk: Int) {
            // Every couple of words, so hands-free mode's commentary ticker moves smoothly.
            (Self.partialString("name", in: draft), (Self.partialString("message", in: draft)?.count ?? 0) / 12)
        }
        let before = snapshot(toolDraft)
        toolDraft = json
        let after = snapshot(json)
        // Refresh the preview every few words of commentary, not on every character.
        if picked.isEmpty, before.name != after.name || before.chunk != after.chunk { reportProgress() }
        let found = Self.picks(in: json)
        guard found.count != picked.count else { return }
        picked = found
        reportProgress()
    }

    /// Every song whose artist and title are both fully written in a (possibly unfinished) tracklist JSON.
    nonisolated static func picks(in json: String) -> [String] {
        let pattern = #""artist"\s*:\s*"((?:[^"\\]|\\.)*)"\s*,\s*"title"\s*:\s*"((?:[^"\\]|\\.)*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(json.startIndex..., in: json)
        return regex.matches(in: json, range: range).compactMap { match -> String? in
            guard let artist = Range(match.range(at: 1), in: json), let title = Range(match.range(at: 2), in: json)
            else { return nil }
            return "\(unescape(json[artist])) \u{2014} \(unescape(json[title]))"
        }
    }

    /// A string field's value from partial JSON, even if it's still being written. Nil until it starts.
    nonisolated static func partialString(_ key: String, in json: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""\#(key)"\s*:\s*"((?:[^"\\]|\\.)*)"#) else { return nil }
        guard let match = regex.firstMatch(in: json, range: NSRange(json.startIndex..., in: json)),
              let range = Range(match.range(at: 1), in: json) else { return nil }
        let value = unescape(json[range]).replacingOccurrences(of: "\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The end of what's been written so far, short enough for one line.
    nonisolated static func preview(_ text: String) -> String? {
        let words = text.split(separator: " ")
        guard !words.isEmpty else { return nil }
        let tail = words.suffix(9).joined(separator: " ")
        return words.count > 9 ? "\u{2026}\(tail)" : tail
    }

    /// Keeps the newest bold heading of the reasoning summary ("**Weighing deep cuts**"), or its first line.
    private func noteThought(_ summary: String) {
        let parts = summary.components(separatedBy: "**")
        // Headings sit between pairs of "**"; one still missing its closing "**" is still being written.
        let headings = parts.indices.filter { $0 % 2 == 1 && $0 < parts.count - 1 }.map { parts[$0] }
        guard let line = headings.last?.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.isEmpty, line.count < 90, line != thought else { return }
        thought = line
        reportProgress()
    }

    nonisolated private static func unescape(_ text: Substring) -> String {
        text.replacingOccurrences(of: #"\""#, with: "\"").replacingOccurrences(of: #"\\"#, with: "\\")
    }

    private func noteChecked(_ entries: ArraySlice<PlaylistEntry>) {
        let now = entries.map { entry in
            ("\(entry.matchedArtist ?? entry.artist) \u{2014} \(entry.matchedTitle ?? entry.title)", entry.resolution == .matched)
        }
        guard now.count != checked.count else { return }
        checked = now
        reportProgress()
    }

    /// Sends voice mode the same progress the chat shows.
    private func reportProgress() {
        let label = statusLabel
        voice?(.progress(StatusReport(title: statusTitle, label: label.label, counter: label.counter,
                                      lines: statusLines, detail: statusDetail)))
    }

    /// Hands voice mode the opening read, once per turn.
    private func tell(_ told: inout Bool) {
        guard !told else { return }
        told = true
        let text = understanding.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            voiceLog("opening read handed to voice (\(text.split(separator: " ").count) words)")
            voice?(.opening(text))
        }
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
        reportProgress()
        await music.resolve(entries) { done in
            self.matched = (done, entries.count)
            self.noteChecked(entries.prefix(done))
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
            reportProgress()
            await music.resolve(added) { done in
                self.matched = (done, added.count)
                self.noteChecked(added.prefix(done))
            }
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
