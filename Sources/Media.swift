import AVFoundation
import ImageIO
import SafariServices
import SwiftUI
import WebKit

// MARK: - Images

/// Loads pictures scaled down to the size shown, so hundreds of shop tiles stay light on memory.
enum ImageLoader {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 80 * 1024 * 1024
        return cache
    }()

    static func cached(_ url: URL, pixels: Int) -> UIImage? {
        cache.object(forKey: "\(pixels)|\(url.absoluteString)" as NSString)
    }

    static func load(_ url: URL, pixels: Int) async -> UIImage? {
        if let hit = cached(url, pixels: pixels) { return hit }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            ImageLoader.shrink(data, pixels: pixels)
        }.value
        if let image {
            let cost = Int(image.size.width * image.size.height * 4)
            cache.setObject(image, forKey: "\(pixels)|\(url.absoluteString)" as NSString, cost: cost)
        }
        return image
    }

    private static func shrink(_ data: Data, pixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

struct RemoteImage: View {
    let url: URL?
    var pixels = 420
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.clear
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            }
        }
        .task(id: url) {
            image = nil
            guard let url else { return }
            let loaded = await ImageLoader.load(url, pixels: pixels)
            if !Task.isCancelled { image = loaded }
        }
    }
}

// MARK: - Looping video

final class LoopingPlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var currentURL: URL?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        if let layer = layer as? AVPlayerLayer {
            layer.player = player
            layer.videoGravity = .resizeAspect
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func update(url: URL, muted: Bool, playing: Bool) {
        if url != currentURL {
            currentURL = url
            looper?.disableLooping()
            player.removeAllItems()
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        }
        player.isMuted = muted
        if playing { player.play() } else { player.pause() }
    }

    func stop() {
        player.pause()
        looper?.disableLooping()
        player.removeAllItems()
    }
}

struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let muted: Bool
    let playing: Bool

    func makeUIView(context: Context) -> LoopingPlayerUIView {
        LoopingPlayerUIView(frame: .zero)
    }

    func updateUIView(_ view: LoopingPlayerUIView, context: Context) {
        view.update(url: url, muted: muted, playing: playing)
    }

    static func dismantleUIView(_ view: LoopingPlayerUIView, coordinator: ()) {
        view.stop()
    }
}

// MARK: - YouTube

struct YouTubePlayer: UIViewRepresentable {
    let videoID: String

    final class Coordinator {
        var loaded: String?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.loaded != videoID else { return }
        context.coordinator.loaded = videoID
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let id = String(videoID.unicodeScalars.filter { allowed.contains($0) })
        // YouTube refuses to play inside apps that don't identify themselves (error 153),
        // so the page is given the app's own address as its origin.
        let origin = "https://\((Bundle.main.bundleIdentifier ?? "com.dude.shoppeek").lowercased())"
        let html = """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;height:100%;background:#000}iframe{width:100%;height:100%;border:0}</style>
        </head><body>
        <iframe src="https://www.youtube.com/embed/\(id)?playsinline=1&autoplay=1&rel=0&loop=1&playlist=\(id)&origin=\(origin)"
        allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
        referrerpolicy="strict-origin-when-cross-origin" allowfullscreen></iframe>
        </body></html>
        """
        view.loadHTMLString(html, baseURL: URL(string: origin))
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }
}

struct SafariPage: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct WebLink: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
