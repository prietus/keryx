import AppKit
import Network

/// What you're listening to or watching, for `/np`.
///
/// macOS has no public, system-wide answer (the menu bar's Now Playing reads a
/// private service that third-party apps can't query since macOS 15.4), so
/// Keryx asks the players directly, through public channels only:
///
/// 1. Any player that speaks the Keryx Now Playing protocol (see below), such
///    as Zplayer: answers a distributed-notification request.
/// 2. Music and Spotify, through AppleScript — only if they're already open;
///    Keryx never launches them.
///
/// ## The protocol
///
/// A player posts the distributed notification `im.keryx.NowPlaying` whenever
/// its track or play state changes, and again whenever it sees
/// `im.keryx.NowPlaying.request`. The payload is a JSON string in the
/// notification's `object` (sandboxed apps can't send `userInfo`):
///
///     {"player": "Zplayer", "title": "…", "artist": "…", "album": "…",
///      "playing": true, "video": false}
///
/// No `title` means nothing is playing in that player.
@MainActor
final class NowPlaying {
    static let shared = NowPlaying()

    static let announcement = Notification.Name("im.keryx.NowPlaying")
    static let request = Notification.Name("im.keryx.NowPlaying.request")

    struct Track: Sendable, Equatable, Decodable {
        var title: String
        var artist: String?
        var album: String?
        var isVideo = false
        var isPlaying = true
        /// The app playing it, e.g. "Music" or "Zplayer".
        var player: String?

        private enum CodingKeys: String, CodingKey {
            case title, artist, album, isVideo = "video", isPlaying = "playing", player
        }

        init(title: String, artist: String?, album: String?, isVideo: Bool = false, isPlaying: Bool = true,
             player: String?) {
            self.title = title
            self.artist = artist?.nilIfBlank
            self.album = album?.nilIfBlank
            self.isVideo = isVideo
            self.isPlaying = isPlaying
            self.player = player
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try c.decode(String.self, forKey: .title)
            artist = try c.decodeIfPresent(String.self, forKey: .artist)?.nilIfBlank
            album = try c.decodeIfPresent(String.self, forKey: .album)?.nilIfBlank
            isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
            isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? true
            player = try c.decodeIfPresent(String.self, forKey: .player)
        }
    }

    /// The latest announcement from each player, by player name.
    private var announced: [String: Track?] = [:]

    private init() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.announcement, object: nil, queue: .main) { note in
            let payload = note.object as? String
            MainActor.assumeIsolated { NowPlaying.shared.receive(payload) }
        }
    }

    /// Records one player's announcement. Exposed for tests.
    func receive(_ payload: String?) {
        guard let data = payload?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let player = (object["player"] as? String) ?? "?"
        let track = (try? JSONDecoder().decode(Track.self, from: data)).flatMap { $0.title.nilIfBlank == nil ? nil : $0 }
        announced[player] = .some(track)
    }

    /// What `/np` found.
    enum Outcome: Equatable {
        case playing(Track)
        case nothing
        /// Nothing found, and these open players refused to answer because
        /// Keryx lacks the Automation permission for them.
        case notPermitted([String])
    }

    /// Asks every source, preferring something that's actually playing.
    func current() async -> Outcome {
        DistributedNotificationCenter.default().postNotificationName(Self.request, object: nil,
                                                                     deliverImmediately: true)
        try? await Task.sleep(for: .milliseconds(400))
        var candidates = announced.values.compactMap { $0 }
        var refused: [String] = []
        for player in [ScriptablePlayer.music, .spotify] {
            switch Self.ask(player) {
            case let .track(track): candidates.append(track)
            case let .notPermitted(name): refused.append(name)
            case .none: break
            }
        }
        if let track = candidates.first(where: \.isPlaying) ?? candidates.first { return .playing(track) }
        return refused.isEmpty ? .nothing : .notPermitted(refused)
    }

    // MARK: - AppleScript (Music, Spotify)

    enum ScriptablePlayer: String {
        case music = "com.apple.Music"
        case spotify = "com.spotify.client"

        var name: String { self == .music ? "Music" : "Spotify" }
    }

    private enum Answer {
        case track(Track)
        case notPermitted(String)
    }

    /// `errAEEventNotPermitted`: the user hasn't allowed Keryx to automate it.
    private static let notPermittedCode = -1743

    /// Reads the current track if the player is open and playing. Never
    /// launches it: Keryx checks it's running before asking. The player is
    /// named as macOS shows it in your language ("Música", "Music").
    private static func ask(_ player: ScriptablePlayer) -> Answer? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: player.rawValue).first
        else { return nil }
        let name = app.localizedName ?? player.name
        let source = """
        tell application id "\(player.rawValue)"
            if player state is playing then
                return {name of current track, artist of current track, album of current track}
            end if
        end tell
        return {}
        """
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if (error?[NSAppleScript.errorNumber] as? Int) == notPermittedCode { return .notPermitted(name) }
        guard let result, result.numberOfItems >= 1,
              let title = result.atIndex(1)?.stringValue?.nilIfBlank else { return nil }
        return .track(Track(title: title, artist: result.atIndex(2)?.stringValue,
                            album: result.atIndex(3)?.stringValue, player: name))
    }

    // MARK: - Phrasing

    /// The `/me` text: "is listening to “Song” by Artist (Player)".
    static func action(for track: Track) -> String {
        let player = track.player.map { " (\($0))" } ?? ""
        switch (track.isVideo, track.artist) {
        case (true, _):
            return String(localized: "np.watching", defaultValue: "is watching “\(track.title)”\(player)")
        case (false, let artist?):
            return String(localized: "np.listening.artist", defaultValue: "is listening to “\(track.title)” by \(artist)\(player)")
        case (false, nil):
            return String(localized: "np.listening", defaultValue: "is listening to “\(track.title)”\(player)")
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - MPD

/// Asks a Music Player Daemon what it's playing, for `/mpd`.
enum MPDClient {
    /// `[password@]host[:port]`; the port defaults to 6600.
    struct Server: Equatable, Sendable {
        var host: String
        var port: UInt16 = 6600
        var password: String?

        /// Without the password, for showing.
        var display: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

        init?(_ text: String) {
            var rest = Substring(text.trimmingCharacters(in: .whitespaces))
            for scheme in ["mpd://", "tcp://"] where rest.lowercased().hasPrefix(scheme) {
                rest = rest.dropFirst(scheme.count)
            }
            if let at = rest.lastIndex(of: "@") {
                password = String(rest[..<at])
                rest = rest[rest.index(after: at)...]
            }
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                host = String(rest[rest.index(after: rest.startIndex)..<close])
                let tail = rest[rest.index(after: close)...]
                if tail.hasPrefix(":") {
                    guard let number = UInt16(tail.dropFirst()), number > 0 else { return nil }
                    port = number
                } else if !tail.isEmpty { return nil }
            } else if let colon = rest.lastIndex(of: ":"), rest.firstIndex(of: ":") == colon {
                host = String(rest[..<colon])
                guard let number = UInt16(rest[rest.index(after: colon)...]), number > 0 else { return nil }
                port = number
            } else {
                host = String(rest)
            }
            guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { return nil }
        }
    }

    enum Failure: LocalizedError {
        case notMPD, refused(String), timedOut

        var errorDescription: String? {
            switch self {
            case .notMPD: String(localized: "that isn’t an MPD server")
            case let .refused(reason): reason
            case .timedOut: String(localized: "no answer")
            }
        }
    }

    /// The `status` and `currentsong` replies as a track; nil when stopped
    /// or paused, or when there's no song.
    static func track(from reply: String) -> NowPlaying.Track? {
        var fields: [String: String] = [:]
        for line in reply.split(whereSeparator: \.isNewline) {
            guard let colon = line.range(of: ": ") else { continue }
            let key = line[..<colon.lowerBound].lowercased()
            if fields[key] == nil { fields[key] = String(line[colon.upperBound...]) }
        }
        guard fields["state"] == "play" else { return nil }
        let file = fields["file"].map { ($0 as NSString).lastPathComponent }
            .map { $0.contains("://") ? $0 : ($0 as NSString).deletingPathExtension }
        guard let title = [fields["title"], fields["name"], file].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            return nil
        }
        // A radio stream names itself in Name and the song in Title.
        let artist = fields["artist"] ?? fields["albumartist"] ?? (fields["title"] != nil ? fields["name"] : nil)
        return NowPlaying.Track(title: title, artist: artist, album: fields["album"], player: "MPD")
    }

    /// Quotes an argument the way the MPD protocol wants.
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func nowPlaying(on server: Server, timeout: Duration = .seconds(5)) async throws -> NowPlaying.Track? {
        guard let port = NWEndpoint.Port(rawValue: server.port) else { throw Failure.notMPD }
        let connection = NWConnection(host: NWEndpoint.Host(server.host), port: port, using: .tcp)
        let conversation = Conversation(connection: connection, password: server.password)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: NowPlaying.Track?.self) { group in
                group.addTask { try await conversation.run() }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw Failure.timedOut
                }
                defer {
                    group.cancelAll()
                    connection.cancel()
                }
                return try await group.next() ?? nil
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// One exchange: greeting, optional password, status and current song.
    private final class Conversation: @unchecked Sendable {
        let connection: NWConnection
        let password: String?
        private let queue = DispatchQueue(label: "im.keryx.mpd")
        private var buffer = Data()
        private var continuation: CheckedContinuation<NowPlaying.Track?, Error>?
        private var greeted = false

        init(connection: NWConnection, password: String?) {
            self.connection = connection
            self.password = password
        }

        func run() async throws -> NowPlaying.Track? {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.continuation = continuation
                    self.connection.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case let .failed(error), let .waiting(error): self?.finish(.failure(error))
                        case .cancelled: self?.finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                    self.receive()
                }
            }
        }

        private func finish(_ result: Result<NowPlaying.Track?, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(with: result)
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data { self.buffer.append(data) }
                self.digest()
                guard self.continuation != nil else { return }
                if let error { self.finish(.failure(error)) } else if done { self.finish(.failure(Failure.notMPD)) } else {
                    self.receive()
                }
            }
        }

        private func digest() {
            guard buffer.count < 1_000_000 else { return finish(.failure(Failure.notMPD)) }
            let text = String(decoding: buffer, as: UTF8.self)
            if !greeted {
                guard let end = text.firstIndex(of: "\n") else {
                    if buffer.count > 512 { finish(.failure(Failure.notMPD)) }
                    return
                }
                guard text.hasPrefix("OK MPD") else { return finish(.failure(Failure.notMPD)) }
                greeted = true
                buffer = Data(text[text.index(after: end)...].utf8)
                var request = "command_list_begin\n"
                if let password, !password.isEmpty { request += "password \(MPDClient.quoted(password))\n" }
                request += "status\ncurrentsong\ncommand_list_end\n"
                connection.send(content: Data(request.utf8), completion: .contentProcessed { [weak self] error in
                    if let error { self?.finish(.failure(error)) }
                })
                return digest()
            }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard text.hasSuffix("\n"), let last = lines.dropLast().last else { return }
            if last == "OK" {
                finish(.success(MPDClient.track(from: text)))
            } else if last.hasPrefix("ACK") {
                let reason = last.range(of: "} ").map { String(last[$0.upperBound...]) } ?? String(last)
                finish(.failure(Failure.refused(reason)))
            }
        }
    }
}
