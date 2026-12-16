import CryptoKit
import Foundation

struct PublicPodcast: Codable, Hashable, Identifiable, Sendable {
    let id: Int
    let title: String
    let publisher: String
    let feedURL: URL
    let artworkURL: URL?

    static let followsKey = "publicPodcastFollows"

    static func follows(in data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    func matches(_ term: String) -> Bool {
        title.localizedStandardContains(term) || publisher.localizedStandardContains(term)
    }
}

actor PodcastDirectory {
    static let shared = PodcastDirectory()

    private let clock = ContinuousClock()
    private var nextRequest: ContinuousClock.Instant?
    private var cache: [String: (ContinuousClock.Instant, [PublicPodcast])] = [:]

    func search(_ term: String, country: String = Locale.current.region?.identifier ?? "US") async throws -> [PublicPodcast] {
        let key = country + ":" + term.lowercased()
        if let (expiry, results) = cache[key], expiry > clock.now { return results }
        while let nextRequest, nextRequest > clock.now {
            try await clock.sleep(until: nextRequest)
        }
        try Task.checkCancellation()
        if let (expiry, results) = cache[key], expiry > clock.now { return results }
        // Apple documents approximately 20 requests per minute.
        nextRequest = clock.now.advanced(by: .seconds(3))

        var components = URLComponents()
        components.scheme = "https"
        components.host = "itunes.apple.com"
        components.path = "/search"
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "country", value: country),
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "entity", value: "podcast"),
            URLQueryItem(name: "limit", value: "30"),
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, _) = try await Self.fetch(url, limit: 512 * 1024)
        let results = try Self.decodeResults(data)
        if cache.count >= 60 { cache.removeAll() }
        cache[key] = (clock.now.advanced(by: .seconds(600)), results)
        return results
    }

    static func decodeResults(_ data: Data) throws -> [PublicPodcast] {
        struct Response: Decodable {
            let results: [Entry]
        }
        struct Entry: Decodable {
            let collectionId: Int?
            let collectionName: String?
            let artistName: String?
            let feedUrl: String?
            let artworkUrl100: String?
        }
        var ids = Set<Int>()
        var feeds = Set<URL>()
        return try JSONDecoder().decode(Response.self, from: data).results.compactMap { entry in
            guard let id = entry.collectionId, let title = entry.collectionName, !title.isEmpty,
                  let feedURL = httpsURL(entry.feedUrl), !ids.contains(id), !feeds.contains(feedURL) else { return nil }
            ids.insert(id)
            feeds.insert(feedURL)
            return PublicPodcast(id: id, title: title, publisher: entry.artistName ?? "",
                                 feedURL: feedURL, artworkURL: httpsURL(entry.artworkUrl100))
        }
    }

    static func episodes(for show: PublicPodcast) async throws -> [PublicPodcastEpisode] {
        let (data, url) = try await fetch(show.feedURL, limit: 16 * 1024 * 1024)
        return try PublicPodcastFeed.parse(data, baseURL: url)
    }

    private static func fetch(_ url: URL, limit: Int) async throws -> (Data, URL) {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let finalURL = http.url, finalURL.scheme == "https",
              response.expectedContentLength <= Int64(limit) else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (data, finalURL)
    }

    static func httpsURL(_ value: String?, relativeTo baseURL: URL? = nil) -> URL? {
        guard let value, let url = URL(string: value, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

struct PublicPodcastEpisode: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let title: String
    let audioURL: URL
    let duration: TimeInterval
    let publishedAt: Date?

    func mediaItem(for show: PublicPodcast) -> MediaItem {
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return MediaItem(
            id: MediaRef.publicPodcastPrefix + "\(show.id):" + digest,
            title: title, subtitle: show.title, artwork: MediaItem.placeholderArtwork,
            kind: .podcasts, duration: duration, creator: show.title,
            publicAudioURL: audioURL, publicArtworkURL: show.artworkURL
        )
    }
}

struct PublicPodcastLibraryEpisode: Codable, Hashable, Sendable, Identifiable {
    static let savedKey = "savedPublicPodcastEpisodes"

    let show: PublicPodcast
    let episode: PublicPodcastEpisode

    var id: MediaRef { item.ref }
    var item: MediaItem { episode.mediaItem(for: show) }

    static func saved(in data: Data) -> [Self] {
        (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
}

final class PublicPodcastFeed: NSObject, XMLParserDelegate {
    private let baseURL: URL
    private let publicationDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "d MMM yyyy HH:mm:ss Z"
        return formatter
    }()
    private var depth = 0
    private var itemDepth: Int?
    private var field = ""
    private var title = ""
    private var guid = ""
    private var duration = ""
    private var publicationDate = ""
    private var audio: URL?
    private var seen = Set<String>()
    private var isRSS = false
    private var episodes: [PublicPodcastEpisode] = []

    private init(baseURL: URL) { self.baseURL = baseURL }

    static func parse(_ data: Data, baseURL: URL) throws -> [PublicPodcastEpisode] {
        let feed = PublicPodcastFeed(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = feed
        guard parser.parse(), feed.isRSS else { throw URLError(.cannotParseResponse) }
        return feed.episodes
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        if depth == 1 { isRSS = elementName == "rss" }
        if depth == 3, elementName == "item" {
            itemDepth = depth
            title = ""
            guid = ""
            duration = ""
            publicationDate = ""
            audio = nil
        }
        guard let itemDepth, depth == itemDepth + 1 else { return }
        field = elementName
        if elementName == "enclosure", audio == nil {
            let type = attributes["type"] ?? ""
            if type.hasPrefix("audio/") || type == "application/octet-stream" || type.isEmpty {
                audio = PodcastDirectory.httpsURL(attributes["url"], relativeTo: baseURL)
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { append(string) }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { append(text) }
    }

    private func append(_ text: String) {
        switch field {
        case "title": title += text
        case "guid": guid += text
        case "itunes:duration": duration += text
        case "pubDate": publicationDate += text
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        defer { depth -= 1 }
        guard let itemDepth else { return }
        if depth == itemDepth + 1 { field = "" }
        guard depth == itemDepth else { return }
        self.itemDepth = nil
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let guid = guid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard episodes.count < 500, !title.isEmpty, let audio else { return }
        let id = guid.isEmpty ? audio.absoluteString : guid
        guard seen.insert(id).inserted else { return }
        let parts = duration.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        let seconds = parts.reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        let safeDuration = seconds.isFinite && (0...604_800).contains(seconds) ? seconds : 0
        episodes.append(PublicPodcastEpisode(
            id: id, title: title, audioURL: audio, duration: safeDuration,
            publishedAt: parsePublicationDate()
        ))
    }

    private func parsePublicationDate() -> Date? {
        let date = publicationDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !date.isEmpty else { return nil }
        let dateWithoutWeekday = date.split(separator: ",", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? date
        return publicationDateFormatter.date(from: dateWithoutWeekday) ?? (try? Date.ISO8601FormatStyle().parse(date))
    }
}
