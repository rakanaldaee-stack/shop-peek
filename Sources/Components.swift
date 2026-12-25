import SwiftUI

enum Theme {
    static let background = Color(red: 0.06, green: 0.07, blue: 0.12)
    static let card = Color(red: 0.12, green: 0.14, blue: 0.22)

    static func color(for rarity: String) -> Color {
        let text = rarity.lowercased()
        if text.contains("uncommon") { return Color(red: 0.25, green: 0.60, blue: 0.25) }
        if text.contains("legendary") { return Color(red: 0.85, green: 0.45, blue: 0.15) }
        if text.contains("epic") { return Color(red: 0.55, green: 0.27, blue: 0.80) }
        if text.contains("rare") { return Color(red: 0.15, green: 0.45, blue: 0.85) }
        if text.contains("icon") { return Color(red: 0.10, green: 0.58, blue: 0.62) }
        if text.contains("marvel") { return Color(red: 0.72, green: 0.16, blue: 0.20) }
        if text.contains("common") || text.isEmpty { return Color(red: 0.38, green: 0.42, blue: 0.50) }
        return Color(red: 0.32, green: 0.34, blue: 0.72)
    }

    static func gradient(for rarity: String) -> LinearGradient {
        let base = color(for: rarity)
        return LinearGradient(colors: [base, base.opacity(0.35)], startPoint: .top, endPoint: .bottom)
    }
}

struct PriceLabel: View {
    let price: Int
    var regular: Int?

    var body: some View {
        HStack(spacing: 4) {
            Text(price == 0 ? "Free" : "\(price) V-Bucks")
                .foregroundColor(.accentColor)
                .fontWeight(.semibold)
            if let regular, regular > price {
                Text("\(regular)")
                    .strikethrough()
                    .foregroundColor(.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

struct EntryCard: View {
    @EnvironmentObject private var model: AppModel
    let entry: ShopEntry

    private var subtitle: String {
        if entry.isBundle { return "Bundle, \(entry.items.count) items" }
        return entry.items.first?.kindName ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemoteImage(url: entry.image)
                .aspectRatio(1, contentMode: .fit)
                .background(Theme.gradient(for: entry.items.first?.rarity ?? ""))
                .overlay(alignment: .topLeading) {
                    if let banner = entry.banner {
                        Text(banner)
                            .font(.caption2.weight(.bold))
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor)
                            .foregroundColor(.black)
                            .clipShape(Capsule())
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if entry.items.contains(where: { model.isWished($0) }) {
                        Image(systemName: "heart.fill")
                            .foregroundColor(.pink)
                            .padding(7)
                            .background(.ultraThinMaterial, in: Circle())
                            .padding(6)
                            .accessibilityLabel("On your wishlist")
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                PriceLabel(price: entry.price, regular: entry.regularPrice)
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct ItemRow: View {
    @EnvironmentObject private var model: AppModel
    let item: CosmeticItem

    var body: some View {
        HStack(spacing: 12) {
            RemoteImage(url: item.imageURL, pixels: 200)
                .frame(width: 60, height: 60)
                .background(Theme.gradient(for: item.rarity))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.body.weight(.semibold))
                    .foregroundColor(.primary)
                Text(item.kindName)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let offer = model.offer(for: item) {
                    PriceLabel(price: offer.price)
                }
            }
            Spacer(minLength: 0)
            Button {
                model.toggleWish(item)
            } label: {
                Image(systemName: model.isWished(item) ? "heart.fill" : "heart")
                    .font(.title3)
                    .foregroundColor(.pink)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(model.isWished(item) ? "Remove from wishlist" : "Add to wishlist")
        }
        .contentShape(Rectangle())
    }
}

struct MessageView: View {
    let icon: String
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(title).font(.headline)
            Text(text)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
