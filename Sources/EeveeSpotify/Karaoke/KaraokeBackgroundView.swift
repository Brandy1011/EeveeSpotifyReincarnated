import SwiftUI

/// Backdrop behind the karaoke lyrics: the SAME cover image as the big
/// visible cover, heavily blurred, light and soft (LyricsNow). The cover
/// does two jobs at once — it is the visible cover AND the background,
/// rendering the background at the same time. A gradient built from the
/// cover's own EDGE colors sits underneath as the base (and as the
/// fallback while no cover has loaded yet), so the background always
/// matches the cover's borders and blends seamlessly. The old dark teal
/// placeholder gradient and the whole-image dominant colors are gone:
/// the dominant colors mixed the cover's bold center artwork into the
/// muddy brown #35 showed. The Metal domain-warp path is also gone —
/// its .metallib does not load in a sideloaded IPA, so it could never
/// render on-device; the SwiftUI blur is deterministic.
@available(iOS 15.0, *)
struct KaraokeBackgroundView: View {
    /// The shared cover loader owned by KaraokeLyricsView. Its downloaded
    /// provider cover is the background image; the locator result below is
    /// only the fallback for tracks whose provider gave no cover URL. The
    /// loader is observed so the background swaps to the blurred cover the
    /// moment the download lands.
    @ObservedObject var coverLoader: KaraokeCoverArtLoader
    /// Portrait and landscape render their backdrop separately (Brandy:
    /// 单独渲染，不能共用): portrait's base gradient runs top→bottom
    /// (cover on top, lyrics below), landscape's runs leading→trailing
    /// (cover left, lyrics right), each sampled from the matching cover
    /// edges so the seam side blends into its own edge colors.
    var isLandscape: Bool = false
    /// Background cover blur radius (points), from the "..." menu's
    /// 背景模糊 slider via KaraokeOptions.backgroundBlurRadius.
    /// Was hardcoded 90, which is why the blur slider seemed dead:
    /// it only ever reached the non-active lyric lines.
    var blurRadius: Double = 90
    @State private var albumArtImage: UIImage?
    /// Gradient from the cover's edge colors; warm neutrals until a cover
    /// has been sampled. Never the old dark teal placeholders.
    @State private var verticalEdgeColors: [Color] = KaraokeBackgroundView.fallbackEdgeColors
    @State private var horizontalEdgeColors: [Color] = KaraokeBackgroundView.fallbackEdgeColors

    /// The downloaded provider cover wins over the locator result.
    private var effectiveImage: UIImage? { coverLoader.image ?? albumArtImage }

    private static let fallbackEdgeColors: [Color] = [
        Color(red: 0.36, green: 0.31, blue: 0.28),
        Color(red: 0.24, green: 0.21, blue: 0.19),
    ]

    var body: some View {
        ZStack {
            // Base layer: edge-color gradient. Always present; it is what
            // the blurred cover fades into at its borders, and the whole
            // background while no cover image exists yet.
            if isLandscape {
                LinearGradient(colors: horizontalEdgeColors, startPoint: .leading, endPoint: .trailing)
                    .ignoresSafeArea()
            } else {
                LinearGradient(colors: verticalEdgeColors, startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            // The cover itself, full-screen and heavily blurred — light and
            // soft. No dark overlay: the old 0.45 black overlay is what made
            // #35's background a muddy brown. The lyrics area adds its own
            // subtle scrim for readability instead.
            if let image = effectiveImage,
               image.size.width > 1, image.size.height > 1 {
                // Color.clear sizes the layer; the fill image is an
                // overlay so its aspect-fill layout size (which can
                // exceed the proposal) can never grow this view past
                // the screen and shove the lyrics content off-edge
                // (Brandy #41/#44 left pale strip).
                Color.clear
                    .overlay(
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: CGFloat(blurRadius))
                    )
                    .clipped()
                    .ignoresSafeArea()
            }
        }
        .ignoresSafeArea()
        .onAppear { loadAlbumArt() }
        // The loader image arrives asynchronously (URL download); refresh
        // the edge colors from it too, so the base gradient matches the
        // real cover the moment it lands.
        .onReceive(coverLoader.$image) { newImage in
            if let newImage { extractEdgeColors(from: newImage) }
        }
    }

    /// AlbumArtLocator checks MPNowPlayingInfoCenter's published artwork
    /// first and only falls back to walking the Now Playing UIView tree.
    /// Reading NowPlayingInfo must happen on the main thread, which
    /// AlbumArtLocator itself already handles.
    private func loadAlbumArt() {
        guard let image = AlbumArtLocator.currentAlbumArt() else {
            writeDebugLog("[Karaoke] no album art from locator — background stays on edge gradient until the provider cover loads")
            return
        }
        albumArtImage = image
        extractEdgeColors(from: image)
    }

    private func extractEdgeColors(from image: UIImage) {
        DispatchQueue.global(qos: .userInitiated).async {
            let vertical = AlbumArtColorExtractor.edgeColors(from: image)
                .map { [Color($0.top), Color($0.middle), Color($0.bottom)] }
            let horizontal = AlbumArtColorExtractor.horizontalEdgeColors(from: image)
                .map { [Color($0.left), Color($0.middle), Color($0.right)] }
            guard vertical != nil || horizontal != nil else { return }
            DispatchQueue.main.async {
                if let vertical { verticalEdgeColors = vertical }
                if let horizontal { horizontalEdgeColors = horizontal }
            }
        }
    }
}
