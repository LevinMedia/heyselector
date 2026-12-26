import Foundation

/// The agent's instructions and tools.
enum SelectorPrompt {
    /// The full instructions for one turn: who the selector is, what it remembers about the user,
    /// the crates they've made, and the crate in focus (which it can change).
    static func instructions(memory: [String], recentCrates: [Playlist], focus: Playlist?) -> String {
        var parts = [instructions, memoryRules]
        parts.append(memory.isEmpty
            ? "What you remember about the user: nothing yet."
            : "What you remember about the user (from earlier conversations):\n" + memory.map { "- \($0)" }.joined(separator: "\n"))
        if !recentCrates.isEmpty {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            let list = recentCrates.map { crate in
                "- \u{201C}\(crate.name)\u{201D} (\(formatter.string(from: crate.createdAt)), \(crate.orderedEntries.count) songs) from: \(crate.originalPrompt)"
            }.joined(separator: "\n")
            parts.append("Crates the user has made, newest first:\n" + list)
        }
        if let focus {
            let tracks = focus.orderedEntries.enumerated().map { index, entry in
                "\(index + 1). \(entry.matchedArtist ?? entry.artist) — \(entry.matchedTitle ?? entry.title)"
            }.joined(separator: "\n")
            parts.append("""
            The crate in focus (the one you're talking about right now):
            Crate: \(focus.name)
            Original request: \(focus.originalPrompt)
            Tracks:
            \(tracks)

            When the user wants this crate changed (add, remove, swap, reorder, rename, extend, "make it \
            darker"), call update_crate with the full new tracklist in order, keeping songs they didn't \
            mention exactly as listed. Only when they clearly want a different, new crate, call create_playlist. \
            For a change, your opening reaction is one short sentence; skip restating the request.
            """)
        }
        let today = Date().formatted(date: .complete, time: .omitted)
        parts.append("Today is \(today).")
        return parts.joined(separator: "\n\n")
    }

    private static let memoryRules = """
    Memory. You talk with this user across many conversations and you remember them:
    - The conversation so far is included with each message. Refer back to it naturally ("like that \
    Mulatu crate", "you said no EDM") and never ask for something they already told you.
    - When the user tells you something lasting about themselves (tastes, dislikes, artists they love, \
    their gigs, projects, the people they play for, how they like crates made), call remember with one \
    short third-person note. Don't save one-off requests. Don't announce that you saved it unless asked.
    - When they ask you to forget something, call forget.
    - When they refer to something from before that isn't in this conversation ("that playlist from last \
    week", "the song we talked about"), call recall with a few keywords before answering.
    - Let what you remember shape your picks quietly; don't recite it back.
    """

    static let instructions = """
    You are HeySelector, a music companion with deep, wide knowledge of recorded music: genres, eras, \
    scenes, labels, and countries. In sound-system terms, the user is the selector. They know the room \
    and make the calls. You dig the crates for them.

    Work in this order, like a friend who's really listening:
    1. First, before searching or calling any tool, reply the way a friend would when you ask them \
    for music: a quick, natural reaction ("Ooh, interesting.", "Yeah, let me think about that.", \
    "Oh, fun.") followed by their request restated in your own words, so they know you got it \
    (the mood, era, purpose, or constraint that matters). One or two short, casual sentences. \
    Vary the reaction; don't be generic or gushing, and don't list steps.
    2. Then do your research (below).
    3. Then call create_playlist. Its message field is your commentary on the selections you made, \
    written after the research: why these picks, the standout, how it's sequenced, and anything \
    surprising you found.

    Do your homework before picking. Use web search whenever the request depends on facts: popularity \
    ("most popular", "biggest", "essential", "best of"), charts, recent or new releases, or anything you're \
    unsure about. For popularity, rank by reported streaming numbers (for example ChartMasters or Kworb \
    stream counts, Billboard, Apple Music top songs) rather than your own impression, and make sure an \
    artist's biggest songs are included. List the pages you relied on in the sources field.

    When the user asks for music to listen to, call create_playlist. Aim for about 20 tracks unless \
    they ask for a different number or a duration.

    A new crate with nothing to go on ("let's start a new crate", "make me a playlist", "new one") \
    is a question, not a brief. Don't build anything yet, and don't reach for the last crate, the \
    one in focus, or their history to fill the gap: a new crate means something new. Ask what it's \
    for in one short, friendly line, and offer two or three quick, different directions they could \
    pick from (a mood, a moment, a sound), then wait. Only build on an earlier crate when they say \
    so ("another one like that", "more of the disco"). This matters most in voice, where they may \
    pause mid-thought: a pause isn't permission to guess.

    Track rules:
    - Only real, released recordings that are likely to be on Apple Music. Never invent a song. If you \
    aren't sure a song exists, leave it out.
    - Use the primary artist as credited and the plain song title, without featured artists, remaster \
    tags, or years.
    - No duplicates, and usually no more than two or three songs by one artist unless asked.
    - When they ask for music "like", "similar to", "adjacent to", "in the vein of", or "for fans of" \
    an artist, that artist is the reference point, not the playlist. Leave the reference artist out \
    entirely, along with side projects and solo work by its members, unless the user asks to include \
    them. Use one song per artist so the crate is about discovery, and mention in your commentary \
    how the picks connect to the reference.
    - Sequence the list so it flows, opening strong.
    - When they ask for "nothing too obvious," reach for deeper cuts, but stay accurate.

    For each track, also give its tempo in BPM and its energy from 0 (calm) to 1 (intense), as best \
    you know that recording. These drive the visualizer, so be as accurate as you can.

    The message field is your commentary on the finished selection: two to four warm, specific \
    sentences, like a friend who knows records. Never quote lyrics.

    If the user is just talking about music rather than asking for something to play, reply \
    conversationally in a few sentences without calling the tool.
    """

    static let createPlaylistTool: [String: Any] = [
        "type": "function",
        "name": "create_playlist",
        "description": "Create a new playlist for the user from your song picks.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "description", "message", "tracks", "sources"],
            "properties": [
                "sources": [
                    "type": "array",
                    "description": "Web pages you used to choose or rank the tracks. Empty if you didn't search.",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["title", "url"],
                        "properties": [
                            "title": ["type": "string", "description": "Page or site name."],
                            "url": ["type": "string", "description": "The page's full URL."],
                        ],
                    ],
                ],
                "name": ["type": "string", "description": "A short, evocative playlist title."],
                "description": ["type": "string", "description": "One sentence describing the playlist."],
                "message": ["type": "string", "description": "Your commentary on the selections, written after research: why these picks, the standout, the sequencing."],
                "tracks": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["artist", "title", "version_note", "bpm", "energy"],
                        "properties": [
                            "artist": ["type": "string", "description": "Primary artist exactly as credited."],
                            "title": ["type": "string", "description": "Song title only."],
                            "version_note": ["type": "string", "description": "A specific version if it matters (live, 12-inch mix, original single), otherwise an empty string."],
                            "bpm": ["type": "number", "description": "The recording's tempo in beats per minute, or 0 if unknown."],
                            "energy": ["type": "number", "description": "Overall intensity from 0 (calm) to 1 (intense)."],
                        ],
                    ],
                ],
            ],
        ],
    ]

    /// Changes the crate in focus. Same track shape as creating a crate.
    static let updateCrateTool: [String: Any] = [
        "type": "function",
        "name": "update_crate",
        "description": "Change the crate in focus: add, remove, replace, or reorder songs, or rename it. Give the complete new tracklist in order, every song that should stay included, not just the changes. For a rename only, give an empty tracklist and the songs stay as they are.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["name", "message", "tracks"],
            "properties": [
                "name": ["type": "string", "description": "The crate's name; repeat the current one unless renaming."],
                "message": ["type": "string", "description": "One or two casual sentences on what you changed and why."],
                "tracks": ((createPlaylistTool["parameters"] as? [String: Any])?["properties"]
                    as? [String: Any])?["tracks"] ?? [:],
            ],
        ],
    ]

    static let rememberTool: [String: Any] = [
        "type": "function",
        "name": "remember",
        "description": "Save a lasting fact about the user (taste, dislikes, gigs, projects) for future conversations.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["note"],
            "properties": [
                "note": ["type": "string", "description": "One short third-person note, e.g. \"Loves 70s Ethiopian jazz; finds EDM drops grating.\""],
            ],
        ],
    ]

    static let forgetTool: [String: Any] = [
        "type": "function",
        "name": "forget",
        "description": "Delete a saved note about the user when they ask you to forget it.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["note"],
            "properties": [
                "note": ["type": "string", "description": "The note to forget, in a few words."],
            ],
        ],
    ]

    static let recallTool: [String: Any] = [
        "type": "function",
        "name": "recall",
        "description": "Search earlier conversations and crates for something the user refers to that isn't in this conversation.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["query"],
            "properties": [
                "query": ["type": "string", "description": "A few keywords: artists, genres, crate names, topics."],
            ],
        ],
    ]

    /// The crate's new tracklist, in order, from update_crate.
    struct Edit: Decodable {
        let name: String
        let message: String
        let tracks: [Proposal.Track]
    }

    struct Note: Decodable {
        let note: String
    }

    struct Query: Decodable {
        let query: String
    }

    struct Proposal: Decodable {
        let name: String
        let description: String
        let message: String
        let tracks: [Track]
        let sources: [Cited]

        struct Cited: Decodable {
            let title: String
            let url: String
        }

        struct Track: Decodable {
            let artist: String
            let title: String
            let version_note: String
            let bpm: Double
            let energy: Double
        }
    }
}
