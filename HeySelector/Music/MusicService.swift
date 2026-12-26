import Foundation
import MusicKit
import Observation

/// Apple Music access: permission, subscription check, catalog matching, and in-app playback.
/// HeySelector never reads the user's library; it only searches the catalog and plays.
@MainActor
@Observable
final class MusicService {
    private(set) var authorization: MusicAuthorization.Status = MusicAuthorization.currentStatus
    private(set) var canPlayCatalog = false
    private(set) var canBecomeSubscriber = false
    private(set) var subscriptionChecked = false
    var lastError: String?

    /// Observed so rows show artwork as soon as songs load.
    private var songCache: [MusicItemID: Song] = [:]

    // Now playing, polled from ApplicationMusicPlayer. Its own change notifications and
    // `playbackTime` aren't reliable enough to drive the play button and scrubber.
    private(set) var isPlaying = false
    private(set) var playbackTime: TimeInterval = 0
    private(set) var currentItemID: String?
    /// The crate that playback was last started from, for "Hey Selector" commands and replies.
    private(set) var nowPlaying: Playlist?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var lastStatus: MusicPlayer.PlaybackStatus?

    var isAuthorized: Bool { authorization == .authorized }

    init() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollPlayer() }
        }
    }

    func pollPlayer() {
        let player = ApplicationMusicPlayer.shared
        let status = player.state.playbackStatus
        if status != lastStatus {
            voiceLog("player status \(status)")
            lastStatus = status
        }
        let playing = status == .playing
        if playing != isPlaying { isPlaying = playing }
        let time = player.playbackTime
        if abs(time - playbackTime) > 0.2 || (time == 0 && playbackTime != 0) { playbackTime = time }
        let id = player.queue.currentEntry?.item?.id.rawValue
        if id != currentItemID { currentItemID = id }
    }

    func togglePlayPause() async {
        let player = ApplicationMusicPlayer.shared
        if player.state.playbackStatus == .playing {
            player.pause()
        } else {
            try? await player.play()
        }
        pollPlayer()
    }

    func seek(to time: TimeInterval) {
        ApplicationMusicPlayer.shared.playbackTime = time
        playbackTime = time
    }

    func next() async {
        try? await ApplicationMusicPlayer.shared.skipToNextEntry()
        pollPlayer()
    }

    func previous() async {
        try? await ApplicationMusicPlayer.shared.skipToPreviousEntry()
        pollPlayer()
    }

    /// The current song from the top.
    func restart() {
        seek(to: 0)
    }

    func connect() async {
        authorization = await MusicAuthorization.request()
        if isAuthorized { await refreshSubscription() }
    }

    func refresh() async {
        authorization = MusicAuthorization.currentStatus
        if isAuthorized { await refreshSubscription() }
    }

    func refreshSubscription() async {
        do {
            let subscription = try await MusicSubscription.current
            canPlayCatalog = subscription.canPlayCatalogContent
            canBecomeSubscriber = subscription.canBecomeSubscriber
        } catch {
            canPlayCatalog = false
            lastError = "Couldn't check your Apple Music subscription. \(error.localizedDescription)"
        }
        subscriptionChecked = true
    }

    func cachedSong(_ id: String?) -> Song? {
        id.flatMap { songCache[MusicItemID($0)] }
    }

    // MARK: Matching

    /// Resolves each entry against the Apple Music catalog, a few at a time.
    func resolve(_ entries: [PlaylistEntry], onProgress: (Int) -> Void = { _ in }) async {
        lastError = nil
        let started = Date()
        defer { turnLog(String(format: "matched %d songs in Apple Music in %.1fs", entries.count, Date().timeIntervalSince(started))) }
        let requests = entries.map { (artist: $0.artist, title: $0.title, note: $0.versionNote) }
        var finished = 0
        var firstError: Error?
        // Small batches: Apple Music rejects bursts of catalog searches.
        for start in stride(from: 0, to: requests.count, by: 3) {
            let batch = start..<min(start + 3, requests.count)
            let results = await withTaskGroup(of: (Int, Result<Song?, Error>).self) { group in
                for index in batch {
                    let request = requests[index]
                    group.addTask {
                        do {
                            return (index, .success(try await Self.bestMatch(artist: request.artist, title: request.title, note: request.note)))
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
                var collected: [(Int, Result<Song?, Error>)] = []
                for await result in group { collected.append(result) }
                return collected
            }
            for (index, result) in results {
                let entry = entries[index]
                switch result {
                case .success(let song?):
                    songCache[song.id] = song
                    entry.appleMusicID = song.id.rawValue
                    entry.matchedTitle = song.title
                    entry.matchedArtist = song.artistName
                    entry.durationSeconds = song.duration
                    entry.resolution = .matched
                case .success(nil):
                    entry.resolution = .notFound
                case .failure(let error):
                    entry.resolution = .failed
                    if firstError == nil { firstError = error }
                }
            }
            finished += results.count
            onProgress(finished)
        }
        if let firstError { lastError = Self.describe(firstError) }
    }

    /// Explains catalog errors, especially the common setup problem of MusicKit not being enabled.
    nonisolated static func describe(_ error: Error) -> String {
        if let tokenError = error as? MusicTokenRequestError {
            switch tokenError {
            case .developerTokenRequestFailed:
                return "Apple Music search isn't available yet: MusicKit needs to be enabled for com.levinmedia.heyselector in your Apple developer account (App Services)."
            case .userNotSignedIn:
                return "Sign in to Apple Music on this device (Settings → your name → Media & Purchases)."
            case .permissionDenied:
                return "Apple Music access is turned off for HeySelector in Settings."
            default:
                return "Apple Music couldn't authorize the request (\(tokenError))."
            }
        }
        return "Apple Music search failed: \(error.localizedDescription)"
    }

    /// Searches the catalog and returns the best confident match, or nil rather than a wrong song.
    /// Throws when the search itself fails, so a setup or network problem isn't mistaken for "not found."
    nonisolated static func bestMatch(artist: String, title: String, note: String) async throws -> Song? {
        var request = MusicCatalogSearchRequest(term: "\(title) \(artist)", types: [Song.self])
        request.limit = 10
        let songs = try await searchWithRetry(request)

        let wantedTitle = normalize(title)
        let wantedArtist = normalize(artist)
        let wantsLive = note.lowercased().contains("live") || title.lowercased().contains("live")
        let rejectWords = ["karaoke", "tribute", "instrumental", "cover", "made famous"]

        var best: (song: Song, score: Int)?
        for song in songs {
            let foundTitle = normalize(song.title)
            let foundArtist = normalize(song.artistName)
            guard !foundTitle.isEmpty, !foundArtist.isEmpty else { continue }

            let artistMatches = foundArtist == wantedArtist
                || foundArtist.contains(wantedArtist) || wantedArtist.contains(foundArtist)
            guard artistMatches else { continue }

            var score: Int
            if foundTitle == wantedTitle {
                score = 10
            } else if foundTitle.contains(wantedTitle) || wantedTitle.contains(foundTitle) {
                score = 5
            } else {
                continue
            }
            if foundArtist == wantedArtist { score += 3 }

            let rawTitle = song.title.lowercased()
            if rawTitle.contains("live") != wantsLive { score -= 4 }
            for word in rejectWords where rawTitle.contains(word) && !title.lowercased().contains(word) {
                score -= 8
            }
            if score > (best?.score ?? 0) { best = (song, score) }
        }
        return (best?.score ?? 0) >= 5 ? best?.song : nil
    }

    /// Retries transient failures (rate limits, network blips) with backoff.
    /// Setup errors like a missing MusicKit service aren't retried.
    nonisolated private static func searchWithRetry(_ request: MusicCatalogSearchRequest) async throws -> MusicItemCollection<Song> {
        let delays: [Double] = [0.6, 1.5, 3.0]
        var attempt = 0
        while true {
            do {
                return try await request.response().songs
            } catch let error as MusicTokenRequestError {
                throw error
            } catch {
                guard attempt < delays.count else { throw error }
                try await Task.sleep(for: .seconds(delays[attempt] + Double.random(in: 0...0.4)))
                attempt += 1
            }
        }
    }

    /// Lowercases, drops bracketed tags and " - remaster" style suffixes, and strips punctuation.
    nonisolated static func normalize(_ text: String) -> String {
        var value = text.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        value = value.replacingOccurrences(of: "\\s*[\\(\\[][^\\)\\]]*[\\)\\]]", with: "", options: .regularExpression)
        if let dash = value.range(of: " - ") { value = String(value[..<dash.lowerBound]) }
        value = value.replacingOccurrences(of: "&", with: " and ")
        value = String(value.filter { $0.isLetter || $0.isNumber || $0 == " " })
        let words = value.split(separator: " ")
        let trimmed = words.first == "the" ? words.dropFirst() : words[...]
        return trimmed.joined(separator: " ")
    }

    // MARK: Playback

    /// Loads catalog songs (for artwork and playback) that aren't cached yet.
    func preload(_ ids: [String]) async {
        let missing = ids.map { MusicItemID($0) }.filter { songCache[$0] == nil }
        guard !missing.isEmpty else { return }
        let request = MusicCatalogResourceRequest<Song>(matching: \.id, memberOf: missing)
        if let response = try? await request.response() {
            for song in response.items { songCache[song.id] = song }
        }
    }

    /// Plays the playlist's matched songs in order inside the app, starting at `start` if given.
    func play(_ entries: [PlaylistEntry], startingAt start: PlaylistEntry? = nil) async {
        lastError = nil
        let ids = entries.compactMap(\.appleMusicID)
        await preload(ids)
        let songs = ids.compactMap { songCache[MusicItemID($0)] }
        guard !songs.isEmpty else {
            lastError = "None of these songs were found in Apple Music."
            return
        }
        let startSong = start?.appleMusicID.flatMap { id in songs.first { $0.id.rawValue == id } }
        nowPlaying = entries.first?.playlist

        let player = ApplicationMusicPlayer.shared
        player.queue = ApplicationMusicPlayer.Queue(for: songs, startingAt: startSong)
        do {
            voiceLog("playing \(songs.count) songs")
            try await player.play()
        } catch {
            voiceLog("play failed: \(error.localizedDescription)")
            lastError = canPlayCatalog
                ? "Couldn't start playback. \(error.localizedDescription)"
                : "Playing full songs needs an Apple Music subscription."
        }
    }
}
