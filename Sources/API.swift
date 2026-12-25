import Foundation

enum APIError: LocalizedError {
    case badStatus(Int)

    var errorDescription: String? {
        switch self {
        case .badStatus(let code): return "The server answered with error \(code)."
        }
    }
}

enum ItemPreview: Equatable {
    case video(URL)
    case youtube(String)
    case audio(URL)
    case none
}

enum API {
    private static func get(_ url: URL, fresh: Bool = false) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 25)
        if fresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw APIError.badStatus(status) }
        return data
    }

    // MARK: Shop

    static func shopData() async throws -> Data {
        try await get(URL(string: "https://fortnite-api.com/v2/shop")!, fresh: true)
    }

    static func parseShop(_ data: Data) throws -> [ShopSection] {
        try JSONDecoder().decode(ShopResponse.self, from: data).sections()
    }

    // MARK: Search every cosmetic

    static func search(_ text: String, type: String?) async throws -> [CosmeticItem] {
        var parts = URLComponents(string: "https://fortnite-api.com/v2/cosmetics/br/search/all")!
        var query = [
            URLQueryItem(name: "name", value: text),
            URLQueryItem(name: "matchMethod", value: "contains")
        ]
        if let type { query.append(URLQueryItem(name: "type", value: type)) }
        parts.queryItems = query
        do {
            let data = try await get(parts.url!)
            let raw = try JSONDecoder().decode(SearchResponse.self, from: data).data.elements
            return raw.map { $0.item(fallbackKind: "other", fallbackName: "Item") }
        } catch APIError.badStatus(404) {
            return []
        }
    }

    // MARK: Previews

    /// Best preview first: in-game video, then YouTube showcase, then sound only.
    static func preview(for item: CosmeticItem) async -> ItemPreview {
        var video: URL?
        var audio: URL?
        let safeID = item.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.id
        if let url = URL(string: "https://prod.fn-api.cc/v1/cosmetics/all/\(safeID)"),
           let data = try? await get(url),
           let json = try? JSONSerialization.jsonObject(with: data) {
            let links = strings(in: json)
            video = pick(links, folder: "/media/video/", ext: ".mp4", id: item.id)
            audio = pick(links, folder: "/media/audio/", ext: ".mp3", id: item.id)
        }
        if let video { return .video(video) }
        if let youtube = item.youtube, !youtube.isEmpty { return .youtube(youtube) }
        if let audio { return .audio(audio) }
        return .none
    }

    private static func pick(_ links: [String], folder: String, ext: String, id: String) -> URL? {
        let matching = links.filter { $0.hasPrefix("https://") && $0.contains(folder) && $0.hasSuffix(ext) }
        let own = matching.first { $0.lowercased().contains("/\(id.lowercased())/") }
        return (own ?? matching.first).flatMap { URL(string: $0) }
    }

    private static func strings(in json: Any) -> [String] {
        if let text = json as? String { return [text] }
        if let list = json as? [Any] { return list.flatMap { strings(in: $0) } }
        if let object = json as? [String: Any] { return object.values.flatMap { strings(in: $0) } }
        return []
    }
}
