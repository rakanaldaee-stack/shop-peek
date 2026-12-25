import AVFoundation
import SwiftUI

/// What to open in the preview sheet: one item, or a bundle with several.
struct DetailTarget: Identifiable {
    let title: String
    let items: [CosmeticItem]
    let entry: ShopEntry?
    var id: String { entry?.id ?? items.first?.id ?? title }

    init(entry: ShopEntry) {
        title = entry.name
        items = entry.items
        self.entry = entry
    }

    init(item: CosmeticItem, entry: ShopEntry?) {
        title = item.name
        items = [item]
        self.entry = entry
    }
}

struct DetailView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let target: DetailTarget
    @State private var selected: CosmeticItem?

    private var item: CosmeticItem? { selected ?? target.items.first }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let item {
                    VStack(alignment: .leading, spacing: 16) {
                        PreviewStage(item: item)
                            .id(item.id)
                        if target.items.count > 1 { picker }
                        info(for: item)
                    }
                    .padding()
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var picker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(target.items) { option in
                    Button {
                        selected = option
                    } label: {
                        RemoteImage(url: option.imageURL, pixels: 200)
                            .frame(width: 68, height: 68)
                            .background(Theme.gradient(for: option.rarity))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(option.id == item?.id ? Color.accentColor : Color.clear, lineWidth: 3)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.name)
                }
            }
        }
    }

    private func info(for item: CosmeticItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(item.name).font(.title2.weight(.bold))
            Text([item.rarity, item.kindName].filter { !$0.isEmpty }.joined(separator: " "))
                .foregroundColor(.secondary)
            if !item.detail.isEmpty { Text(item.detail) }
            if let entry = target.entry {
                HStack {
                    Text(entry.isBundle ? "Bundle price" : "Price")
                    Spacer()
                    PriceLabel(price: entry.price, regular: entry.regularPrice)
                }
                if let leaves = entry.leaves, leaves > Date() {
                    HStack {
                        Text("Leaves the shop")
                        Spacer()
                        Text(leaves, style: .relative).foregroundColor(.secondary)
                    }
                }
            } else {
                Text("Not in today's shop").foregroundColor(.secondary)
            }
            Button {
                model.toggleWish(item)
            } label: {
                Label(
                    model.isWished(item) ? "Remove from wishlist" : "Add to wishlist",
                    systemImage: model.isWished(item) ? "heart.slash.fill" : "heart.fill"
                )
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
        }
    }
}

/// Shows the item moving: in-game video, or YouTube, or the picture with its sound.
struct PreviewStage: View {
    let item: CosmeticItem
    @State private var preview: ItemPreview?
    @State private var playing = true
    @AppStorage("mutePreviews") private var muted = false
    @State private var link: WebLink?
    @State private var audioPlayer: AVPlayer?

    private var searchURL: URL? {
        var parts = URLComponents(string: "https://www.youtube.com/results")
        parts?.queryItems = [
            URLQueryItem(name: "search_query", value: "Fortnite \(item.name) \(item.kindName) in game")
        ]
        return parts?.url
    }

    var body: some View {
        VStack(spacing: 10) {
            stage
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            controls
        }
        .task { preview = await API.preview(for: item) }
        .onDisappear { audioPlayer?.pause() }
        .sheet(item: $link) { SafariPage(url: $0.url).ignoresSafeArea() }
    }

    @ViewBuilder
    private var stage: some View {
        if case .youtube(let id)? = preview {
            YouTubePlayer(videoID: id)
                .aspectRatio(16 / 9, contentMode: .fit)
        } else {
            // The picture stays underneath, so there is something to see while a video loads.
            ZStack {
                Theme.gradient(for: item.rarity)
                RemoteImage(url: item.imageURL, pixels: 1000)
                if case .video(let url)? = preview {
                    LoopingVideo(url: url, muted: muted, playing: playing)
                }
                if preview == nil { ProgressView().controlSize(.large) }
            }
            .aspectRatio(1, contentMode: .fit)
            .contentShape(Rectangle())
            .onTapGesture { playing.toggle() }
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 10) {
            switch preview {
            case .video?:
                Button {
                    playing.toggle()
                } label: {
                    Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
                }
                Button {
                    muted.toggle()
                } label: {
                    Label(muted ? "Unmute" : "Mute", systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
            case .audio(let url)?:
                Button {
                    toggleAudio(url)
                } label: {
                    Label(audioPlayer == nil ? "Play sound" : "Stop sound", systemImage: audioPlayer == nil ? "play.fill" : "stop.fill")
                }
            default:
                EmptyView()
            }
            if preview != nil, let searchURL {
                Button {
                    playing = false
                    link = WebLink(url: searchURL)
                } label: {
                    Label("More videos", systemImage: "magnifyingglass")
                }
            }
        }
        .buttonStyle(.bordered)
        .font(.subheadline)
        .lineLimit(1)
    }

    private func toggleAudio(_ url: URL) {
        if let current = audioPlayer {
            current.pause()
            audioPlayer = nil
        } else {
            let player = AVPlayer(url: url)
            player.play()
            audioPlayer = player
        }
    }
}
