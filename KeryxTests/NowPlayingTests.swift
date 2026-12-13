import Testing
import Foundation
@testable import Keryx

@MainActor
@Suite("Now playing")
struct NowPlayingTests {
    @Test("A player's JSON announcement decodes, blank fields dropped")
    func decode() throws {
        let json = #"{"player":"Zplayer","title":"Life on Mars?","artist":"David Bowie","album":" ","playing":true}"#
        let track = try JSONDecoder().decode(NowPlaying.Track.self, from: Data(json.utf8))
        #expect(track.title == "Life on Mars?")
        #expect(track.artist == "David Bowie")
        #expect(track.album == nil)
        #expect(track.isPlaying)
        #expect(!track.isVideo)
        #expect(track.player == "Zplayer")
    }

    @Test("/np reads as an action: listening, with or without artist, or watching")
    func phrasing() {
        #expect(NowPlaying.action(for: .init(title: "Song", artist: "Artist", album: nil, player: "Music"))
                == "is listening to “Song” by Artist (Music)")
        #expect(NowPlaying.action(for: .init(title: "Song", artist: nil, album: nil, player: nil))
                == "is listening to “Song”")
        #expect(NowPlaying.action(for: .init(title: "Film", artist: nil, album: nil, isVideo: true, player: "IINA"))
                == "is watching “Film” (IINA)")
    }

    @Test("An MPD address: host, port, password, IPv6")
    func mpdServer() {
        #expect(MPDClient.Server("master.local")?.port == 6600)
        #expect(MPDClient.Server("master.local:6601")?.port == 6601)
        #expect(MPDClient.Server("master.local:6601")?.host == "master.local")
        #expect(MPDClient.Server("s3cr@t@10.0.0.2:6600")?.password == "s3cr@t")
        #expect(MPDClient.Server("s3cr@t@10.0.0.2:6600")?.display == "10.0.0.2:6600")
        #expect(MPDClient.Server("[fe80::1]:6602")?.host == "fe80::1")
        #expect(MPDClient.Server("fe80::1")?.port == 6600)
        #expect(MPDClient.Server("mpd://host")?.host == "host")
        #expect(MPDClient.Server("host:nope") == nil)
        #expect(MPDClient.Server("") == nil)
    }

    @Test("MPD's reply becomes a track only while it plays")
    func mpdReply() {
        let playing = "volume: 80\nstate: play\nfile: rock/a.flac\nTitle: Song: Two\nArtist: Band\nAlbum: LP\nOK\n"
        #expect(MPDClient.track(from: playing)
                == NowPlaying.Track(title: "Song: Two", artist: "Band", album: "LP", player: "MPD"))
        #expect(MPDClient.track(from: "state: pause\nfile: a.flac\nTitle: Song\nOK\n") == nil)
        #expect(MPDClient.track(from: "state: stop\nOK\n") == nil)
        #expect(MPDClient.track(from: "state: play\nfile: rock/untagged.mp3\nOK\n")?.title == "untagged")
        let radio = MPDClient.track(from: "state: play\nfile: http://r.example/stream\nName: Radio X\nTitle: Live Set\nOK\n")
        #expect(radio?.title == "Live Set")
        #expect(radio?.artist == "Radio X")
        #expect(MPDClient.quoted("a\"b\\c") == "\"a\\\"b\\\\c\"")
    }
}
