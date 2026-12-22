import Foundation

/// The agent's instructions and tools.
enum SelectorPrompt {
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
