import Foundation
import SwiftData

/// One saved conversation. Home keeps one thread going (until "New chat"); every crate has its own.
/// The ChatGPT plan route keeps nothing server-side, so this is the agent's memory of what was said.
@Model
final class ChatThread {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// The crate this thread is about; nil for a home conversation.
    var crateID: UUID?
    @Relationship(deleteRule: .cascade, inverse: \ChatMessage.thread)
    var messages: [ChatMessage]? = []

    init(crateID: UUID? = nil) {
        self.crateID = crateID
    }

    var orderedMessages: [ChatMessage] {
        (messages ?? []).sorted { ($0.createdAt, $0.order) < ($1.createdAt, $1.order) }
    }

    /// Adds a message at the end of the thread.
    @discardableResult
    func append(_ role: ChatMessage.Role, _ text: String, sources: [Source] = [], workLog: WorkLog? = nil,
                crateID: UUID? = nil, in context: ModelContext) -> ChatMessage {
        let message = ChatMessage(role: role, text: text)
        message.order = (messages?.map(\.order).max() ?? -1) + 1
        message.sources = sources
        message.workLog = workLog
        message.crateID = crateID
        context.insert(message)
        message.thread = self
        updatedAt = Date()
        return message
    }

    /// The crate this conversation last made or changed, if it still exists.
    func latestCrate(in context: ModelContext) -> Playlist? {
        for message in orderedMessages.reversed() {
            if let id = message.crateID, let crate = context.playlist(id) { return crate }
        }
        return nil
    }

    /// The thread as Responses API input: the most recent turns, newest last, trimmed to a budget,
    /// plus the IDs of the messages it included. Older turns stay reachable through the `recall` tool,
    /// which skips exactly the messages sent here.
    func history(in context: ModelContext, maxMessages: Int = 40,
                 maxCharacters: Int = 16_000) -> (items: [[String: Any]], ids: Set<UUID>) {
        var items: [[String: Any]] = []
        var ids: Set<UUID> = []
        var used = 0
        for message in orderedMessages.reversed() {
            var text = message.text
            if let id = message.crateID, let crate = context.playlist(id) {
                let tracks = crate.orderedEntries.prefix(30)
                    .map { "\($0.matchedArtist ?? $0.artist) — \($0.matchedTitle ?? $0.title)" }
                    .joined(separator: "; ")
                text += "\n[Crate \u{201C}\(crate.name)\u{201D}, \(crate.orderedEntries.count) songs: \(tracks)]"
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if used + text.count > maxCharacters || items.count >= maxMessages { break }
            used += text.count
            ids.insert(message.id)
            items.append(["role": message.role == .user ? "user" : "assistant", "content": text])
        }
        return (Array(items.reversed()), ids)
    }

    // MARK: - Finding threads

    /// The home conversation the user was last in, if any.
    static func latestHome(in context: ModelContext) -> ChatThread? {
        var descriptor = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.crateID == nil },
                                                     sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// The crate's own thread, created (and seeded with how the crate was made) on first use.
    static func forCrate(_ crate: Playlist, in context: ModelContext) -> ChatThread {
        let id: UUID? = crate.id
        var descriptor = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.crateID == id })
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first { return existing }

        let thread = ChatThread(crateID: crate.id)
        context.insert(thread)
        if !crate.originalPrompt.isEmpty { thread.append(.user, crate.originalPrompt, in: context) }
        if !crate.understanding.isEmpty { thread.append(.selector, crate.understanding, in: context) }
        if let log = crate.workLog { thread.append(.selector, "", workLog: log, in: context) }
        if !crate.selectorMessage.isEmpty {
            thread.append(.selector, crate.selectorMessage, sources: crate.sources, in: context)
        }
        try? context.save()
        return thread
    }

    /// Removes a crate's thread along with the crate.
    static func deleteThread(forCrate crateID: UUID, in context: ModelContext) {
        let id: UUID? = crateID
        let descriptor = FetchDescriptor<ChatThread>(predicate: #Predicate { $0.crateID == id })
        for thread in (try? context.fetch(descriptor)) ?? [] { context.delete(thread) }
    }
}

@Model
final class ChatMessage {
    enum Role: String { case user, selector }

    var id: UUID = UUID()
    var createdAt: Date = Date()
    /// Tie-breaker for messages saved in the same instant.
    var order: Int = 0
    var roleRaw: String = Role.user.rawValue
    var text: String = ""
    var sourcesJSON: String = ""
    var workLogJSON: String = ""
    /// A crate this reply made or changed, shown with a Play button.
    var crateID: UUID?
    var thread: ChatThread?

    init(role: Role, text: String) {
        self.roleRaw = role.rawValue
        self.text = text
    }

    var role: Role { Role(rawValue: roleRaw) ?? .user }

    var sources: [Source] {
        get { (try? JSONDecoder().decode([Source].self, from: Data(sourcesJSON.utf8))) ?? [] }
        set { sourcesJSON = newValue.isEmpty ? "" : (try? String(decoding: JSONEncoder().encode(newValue), as: UTF8.self)) ?? "" }
    }

    var workLog: WorkLog? {
        get { try? JSONDecoder().decode(WorkLog.self, from: Data(workLogJSON.utf8)) }
        set { workLogJSON = newValue.flatMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) } ?? "" }
    }
}

/// Something lasting the selector learned about the user ("can't stand EDM drops",
/// "DJs a Sunday brunch set"). Every request includes these, across all conversations.
@Model
final class MemoryNote {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var text: String = ""

    init(text: String) {
        self.text = text
    }

    static let limit = 60

    static func all(in context: ModelContext) -> [MemoryNote] {
        (try? context.fetch(FetchDescriptor<MemoryNote>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
    }

    /// Saves a note unless it's already known. Keeps the newest `limit` notes.
    static func remember(_ text: String, in context: ModelContext) -> String {
        let note = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return "Nothing to save." }
        let notes = all(in: context)
        if notes.contains(where: { $0.text.searchFolded == note.searchFolded }) {
            return "Already remembered."
        }
        context.insert(MemoryNote(text: note))
        for old in notes.dropLast(limit - 1) { context.delete(old) }
        try? context.save()
        return "Saved."
    }

    /// Deletes notes that match the description: the whole phrase on word boundaries, or most of
    /// its meaningful words (whole words, ignoring filler like "the" or "thing").
    static func forget(_ text: String, in context: ModelContext) -> String {
        let query = fold(text)
        guard !query.isEmpty else { return "Say which note to forget." }
        let words = keywords(query)
        let matches = all(in: context).filter { note in
            let body = fold(note.text)
            guard !body.isEmpty else { return false }
            if " \(body) ".contains(" \(query) ") || " \(query) ".contains(" \(body) ") { return true }
            guard !words.isEmpty else { return false }
            let overlap = words.intersection(keywords(body)).count
            return Double(overlap) / Double(words.count) >= 0.6
        }
        guard !matches.isEmpty else { return "No saved note matched." }
        for note in matches { context.delete(note) }
        try? context.save()
        return "Forgot: " + matches.map(\.text).joined(separator: "; ")
    }

    /// The whole words in folded text that say something, for matching notes.
    private static func keywords(_ folded: String) -> Set<String> {
        Set(folded.split(separator: " ").map(String.init).filter { $0.count > 2 && !stopwords.contains($0) })
    }

    private static let stopwords: Set<String> = [
        "the", "and", "that", "this", "these", "those", "with", "for", "about", "from", "into", "but", "not",
        "are", "was", "were", "has", "have", "had", "its", "they", "them", "their", "you", "your", "user",
        "any", "all", "one", "thing", "things", "stuff", "note", "notes", "something", "anything", "what",
    ]
}

// MARK: - Recall

enum Recall {
    /// Searches every saved conversation and crate for the query and returns the best matches
    /// as short dated snippets, for the `recall` tool. `inContext` is the messages the model
    /// already has this turn, which are skipped.
    static func search(_ query: String, excluding inContext: Set<UUID>, in context: ModelContext) -> String {
        let terms = fold(query).split(separator: " ").map(String.init).filter { $0.count > 2 }
        guard !terms.isEmpty else { return "Give a few words to search for." }

        var hits: [(score: Int, date: Date, line: String)] = []
        let formatter = DateFormatter()
        formatter.dateStyle = .medium

        var messages = FetchDescriptor<ChatMessage>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        messages.fetchLimit = 3000
        for message in (try? context.fetch(messages)) ?? [] where !inContext.contains(message.id) {
            let body = fold(message.text)
            let score = terms.filter { body.contains($0) }.count
            guard score > 0 else { continue }
            var place = "home chat"
            if let crateID = message.thread?.crateID, let crate = context.playlist(crateID) {
                place = "chat about \u{201C}\(crate.name)\u{201D}"
            }
            let who = message.role == .user ? "User" : "You"
            hits.append((score, message.createdAt,
                         "[\(formatter.string(from: message.createdAt)), \(place)] \(who): \(snippet(message.text))"))
        }

        for crate in (try? context.fetch(FetchDescriptor<Playlist>())) ?? [] {
            let tracks = crate.orderedEntries.map { "\($0.artist) \($0.title)" }.joined(separator: " ")
            let body = fold([crate.name, crate.summary, crate.originalPrompt, tracks].joined(separator: " "))
            let score = terms.filter { body.contains($0) }.count
            guard score > 0 else { continue }
            let picks = crate.orderedEntries.prefix(8).map { "\($0.artist) — \($0.title)" }.joined(separator: "; ")
            hits.append((score + 1, crate.createdAt,
                         "[\(formatter.string(from: crate.createdAt)), crate] \u{201C}\(crate.name)\u{201D} from \u{201C}\(crate.originalPrompt)\u{201D}: \(picks)"))
        }

        let best = hits.sorted { ($0.score, $0.date) > ($1.score, $1.date) }.prefix(10)
        return best.isEmpty ? "Nothing in past conversations matched." : best.map(\.line).joined(separator: "\n")
    }

    private static func snippet(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 280 ? String(flat.prefix(280)) + "…" : flat
    }
}

/// Lowercased, accent-free words, for loose text matching.
private func fold(_ text: String) -> String { text.searchFolded }

extension String {
    var searchFolded: String {
        let folded = lowercased().folding(options: .diacriticInsensitive, locale: nil)
        return String(folded.map { $0.isLetter || $0.isNumber ? $0 : " " })
            .split(separator: " ").joined(separator: " ")
    }
}

extension ModelContext {
    func playlist(_ id: UUID) -> Playlist? {
        var descriptor = FetchDescriptor<Playlist>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }
}
