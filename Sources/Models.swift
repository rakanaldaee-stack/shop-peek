import Foundation

// MARK: - App models

struct CosmeticItem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
    let kind: String
    let kindName: String
    let rarity: String
    let image: String?
    let youtube: String?

    var imageURL: URL? { image.flatMap { URL(string: $0) } }
}

struct ShopEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let price: Int
    let regularPrice: Int
    let banner: String?
    let image: URL?
    let leaves: Date?
    let isBundle: Bool
    let items: [CosmeticItem]
}

struct ShopSection: Identifiable {
    let id: String
    let rank: Int
    var entries: [ShopEntry]
}

enum KindFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case skins = "Skins"
    case emotes = "Emotes"
    case pickaxes = "Pickaxes"
    case backBling = "Back Bling"
    case gliders = "Gliders"
    case wraps = "Wraps"
    case shoes = "Kicks"
    case tracks = "Jam Tracks"

    var id: String { rawValue }

    /// The type name the data source uses, or nil for "All".
    var apiType: String? {
        switch self {
        case .all: return nil
        case .skins: return "outfit"
        case .emotes: return "emote"
        case .pickaxes: return "pickaxe"
        case .backBling: return "backpack"
        case .gliders: return "glider"
        case .wraps: return "wrap"
        case .shoes: return "shoe"
        case .tracks: return "track"
        }
    }

    func matches(_ entry: ShopEntry) -> Bool {
        guard let apiType else { return true }
        return entry.items.contains { $0.kind == apiType }
    }
}

// MARK: - Raw API shapes

/// Decodes an array but skips broken elements, so one odd item can't break the whole shop.
struct LossyArray<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct Skip: Decodable {}

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [Element] = []
        while !container.isAtEnd {
            let index = container.currentIndex
            if let value = try? container.decode(Element.self) {
                result.append(value)
            } else {
                _ = try? container.decode(Skip.self)
            }
            if container.currentIndex == index { break }
        }
        elements = result
    }
}

struct RawValue: Decodable {
    let value: String?
    let displayValue: String?
}

struct RawImages: Decodable {
    let smallIcon: String?
    let icon: String?
    let featured: String?
    let small: String?
    let large: String?
    let wide: String?

    var best: String? { featured ?? icon ?? large ?? wide ?? smallIcon ?? small }
}

/// One shape that covers cosmetics, cars, instruments, LEGO kits and jam tracks.
struct RawItem: Decodable {
    let id: String
    let name: String?
    let title: String?
    let artist: String?
    let description: String?
    let type: RawValue?
    let rarity: RawValue?
    let series: RawValue?
    let images: RawImages?
    let albumArt: String?
    let showcaseVideo: String?

    func item(fallbackKind: String, fallbackName: String) -> CosmeticItem {
        CosmeticItem(
            id: id,
            name: name ?? title ?? "Unknown",
            detail: description ?? artist ?? "",
            kind: type?.value ?? fallbackKind,
            kindName: type?.displayValue ?? fallbackName,
            rarity: series?.value ?? rarity?.displayValue ?? "",
            image: images?.best ?? albumArt,
            youtube: showcaseVideo
        )
    }
}

struct RawEntry: Decodable {
    struct Bundle: Decodable {
        let name: String?
        let image: String?
    }

    struct Layout: Decodable {
        let name: String?
        let rank: Int?
    }

    struct Render: Decodable {
        let image: String?
    }

    struct DisplayAsset: Decodable {
        let renderImages: [Render]?
    }

    let offerId: String
    let finalPrice: Int
    let regularPrice: Int
    let outDate: String?
    let banner: RawValue?
    let bundle: Bundle?
    let layout: Layout?
    let newDisplayAsset: DisplayAsset?
    let brItems: LossyArray<RawItem>?
    let tracks: LossyArray<RawItem>?
    let instruments: LossyArray<RawItem>?
    let cars: LossyArray<RawItem>?
    let legoKits: LossyArray<RawItem>?

    func entry() -> ShopEntry? {
        var items: [CosmeticItem] = []
        items += (brItems?.elements ?? []).map { $0.item(fallbackKind: "other", fallbackName: "Item") }
        items += (tracks?.elements ?? []).map { $0.item(fallbackKind: "track", fallbackName: "Jam Track") }
        items += (instruments?.elements ?? []).map { $0.item(fallbackKind: "instrument", fallbackName: "Instrument") }
        items += (cars?.elements ?? []).map { $0.item(fallbackKind: "car", fallbackName: "Car") }
        items += (legoKits?.elements ?? []).map { $0.item(fallbackKind: "lego", fallbackName: "LEGO Kit") }
        guard let first = items.first else { return nil }

        let render = newDisplayAsset?.renderImages?.first?.image
        let picture = bundle?.image ?? render ?? first.image
        return ShopEntry(
            id: offerId,
            name: bundle?.name ?? first.name,
            price: finalPrice,
            regularPrice: regularPrice,
            banner: banner?.value,
            image: picture.flatMap { URL(string: $0) },
            leaves: outDate.flatMap { DateParser.parse($0) },
            isBundle: bundle != nil,
            items: items
        )
    }
}

struct ShopResponse: Decodable {
    struct Payload: Decodable {
        let date: String?
        let entries: LossyArray<RawEntry>
    }

    let data: Payload

    func sections() -> [ShopSection] {
        var byName: [String: ShopSection] = [:]
        for raw in data.entries.elements {
            guard let entry = raw.entry() else { continue }
            let trimmed = (raw.layout?.name ?? "").trimmingCharacters(in: .whitespaces)
            let name = trimmed.isEmpty ? "More" : trimmed
            var section = byName[name] ?? ShopSection(id: name, rank: raw.layout?.rank ?? -1, entries: [])
            if !section.entries.contains(where: { $0.id == entry.id }) {
                section.entries.append(entry)
            }
            byName[name] = section
        }
        return byName.values.sorted { left, right in
            left.rank == right.rank ? left.id < right.id : left.rank > right.rank
        }
    }
}

struct SearchResponse: Decodable {
    let data: LossyArray<RawItem>
}

enum DateParser {
    static func parse(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    /// The shop rolls over at 00:00 UTC.
    static func nextReset(after now: Date = Date()) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: today) ?? now.addingTimeInterval(86400)
    }
}
