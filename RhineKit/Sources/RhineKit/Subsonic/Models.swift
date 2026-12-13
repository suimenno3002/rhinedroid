import Foundation

/// Subsonic / Navidrome 0.47 response models (subset used by the app).
public struct Album: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let artist: String?
    public let artistId: String?
    public let year: Int?
    public let genre: String?
    public let coverArt: String?
    public let songCount: Int?
    public let duration: Int?
    public let created: String?
    public var song: [Song]?
}

public struct Song: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let album: String?
    public let albumId: String?
    public let artist: String?
    public let track: Int?
    public let discNumber: Int?
    public let year: Int?
    public let genre: String?
    public let coverArt: String?
    public let duration: Int?
    public let bitRate: Int?
    public let suffix: String?
    public let contentType: String?
    public let starred: String?
}

public struct Genre: Codable, Hashable, Sendable {
    public let value: String
    public let songCount: Int?
    public let albumCount: Int?
}

public struct Playlist: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let songCount: Int?
    public let duration: Int?
    public let owner: String?
    public let coverArt: String?
    public let changed: String?
    public var entry: [Song]?
}

public struct SearchResult: Codable, Sendable {
    public var album: [Album]?
    public var song: [Song]?

    public init(album: [Album]? = nil, song: [Song]? = nil) {
        self.album = album
        self.song = song
    }
}

public struct Lyrics: Codable, Sendable {
    public let artist: String?
    public let title: String?
    public let value: String?
}

/// OpenSubsonic `getLyricsBySongId` structured lyrics entry (`lyricsList.structuredLyrics[]`).
public struct StructuredLyric: Codable, Hashable, Sendable {
    public struct Line: Codable, Hashable, Sendable {
        public let start: Int?
        public let value: String

        public init(start: Int? = nil, value: String) {
            self.start = start
            self.value = value
        }

        enum CodingKeys: String, CodingKey { case start, value }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.start = try c.decodeIfPresent(Int.self, forKey: .start)
            self.value = try c.decodeIfPresent(String.self, forKey: .value) ?? ""
        }
    }

    public let lang: String?
    public let synced: Bool?
    public let offset: Int?
    public let line: [Line]?

    public init(lang: String? = nil, synced: Bool? = nil, offset: Int? = nil, line: [Line]? = nil) {
        self.lang = lang
        self.synced = synced
        self.offset = offset
        self.line = line
    }
}

public struct LyricsList: Codable, Sendable {
    public let structuredLyrics: [StructuredLyric]?
}

public struct AlbumInfo: Codable, Hashable, Sendable {
    public let notes: String?
    public let musicBrainzId: String?
    public let lastFmUrl: String?

    public init(notes: String? = nil, musicBrainzId: String? = nil, lastFmUrl: String? = nil) {
        self.notes = notes
        self.musicBrainzId = musicBrainzId
        self.lastFmUrl = lastFmUrl
    }

    /// Strips Last.fm link footers, HTML tags and entities from Subsonic `getAlbumInfo2` notes.
    public var cleanedNotes: String? { Self.cleanNotes(notes) }

    public static func cleanNotes(_ raw: String?) -> String? {
        guard var text = raw, !text.isEmpty else { return nil }
        text = text.replacingOccurrences(of: "<br\\s*/?>|</p>|<p>", with: "\n", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<a\\b[^>]*>[^<]*last\\.fm[^<]*</a>\\s*\\.?", with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, plain) in [("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: plain)
        }
        let paragraphs = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var collapsed: [String] = []
        for line in paragraphs {
            if line.isEmpty {
                if collapsed.last?.isEmpty == false { collapsed.append("") }
            } else {
                collapsed.append(line)
            }
        }
        let cleaned = collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Envelope for `{"subsonic-response": {...}}`.
struct Envelope<Body: Decodable>: Decodable {
    let response: Body
    enum CodingKeys: String, CodingKey { case response = "subsonic-response" }
}

struct ResponseBody: Decodable {
    struct Failure: Decodable { let code: Int; let message: String? }
    let status: String
    let error: Failure?
    let serverVersion: String?
    let albumList2: AlbumList?
    let album: Album?
    let albumInfo: AlbumInfo?
    let genres: GenreList?
    let playlists: PlaylistList?
    let playlist: Playlist?
    let searchResult3: SearchResult?
    let lyrics: Lyrics?
    let lyricsList: LyricsList?
    let starred2: SearchResult?

    struct AlbumList: Decodable { let album: [Album]? }
    struct GenreList: Decodable { let genre: [Genre]? }
    struct PlaylistList: Decodable { let playlist: [Playlist]? }
}
