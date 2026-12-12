import SwiftUI
import UIKit

/// In-memory cover cache shared by the karaoke view's big cover and the
/// blurred background, so one download serves both. Keyed by URL string.
final class KaraokeCoverArtCache {
    static let shared = KaraokeCoverArtCache()
    private let cache = NSCache<NSString, UIImage>()
    private init() { cache.countLimit = 8 }
    func image(for urlString: String) -> UIImage? { cache.object(forKey: urlString as NSString) }
    func set(_ image: UIImage, for urlString: String) { cache.setObject(image, forKey: urlString as NSString) }
}

/// Loads the current track's album cover for the karaoke view. Primary
/// source is the lyrics provider's cover URL (carried on
/// KaraokeLyricsDto.coverArtURL — QQ via y.gtimg.cn, NetEase via the Seoul
/// detail endpoint, Qishui via seo_track); AlbumArtLocator (Spotify's
/// published Now Playing artwork) is the fallback when the provider gave
/// no URL or the download fails. The locator alone was unreliable on-device
/// (it returned nothing and the view fell back to the flat placeholder
/// gradient), so the provider URL is now the primary source.
@available(iOS 15.0, *)
final class KaraokeCoverArtLoader: ObservableObject {
    @Published private(set) var image: UIImage?
    private var currentURLString: String?
    /// Track the current image/load belongs to. The load key is
    /// (trackId, url): with the URL alone, a track change whose new
    /// lyrics (and cover URL) hadn't arrived yet called load(nil)
    /// while currentURLString was already nil, hit the same-URL
    /// no-op, and kept the previous song's cover on screen.
    private var currentTrackId: String?
    private var task: URLSessionDataTask?

    /// Starts (or reuses) the load for `urlString`. Safe to call on every
    /// track/lyrics change: a repeated call for the same URL is a no-op
    /// once the image is loaded, and a failed download is retried on the
    /// next call instead of being stuck on the placeholder.
    func load(urlString: String?, trackId: String? = nil) {
        let trimmed = urlString?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = (trimmed?.isEmpty == false) ? trimmed : nil
        if url == currentURLString, trackId == currentTrackId, image != nil { return }
        if trackId != currentTrackId {
            writeDebugLog("[Karaoke] cover reload for track \(trackId ?? "nil") (url: \(url ?? "nil"))")
        }
        if let url, url != currentURLString {
            writeDebugLog("[Karaoke] cover updated from provider URL for track \(trackId ?? "nil"): \(url)")
        }
        currentURLString = url
        currentTrackId = trackId
        task?.cancel()
        task = nil
        guard let url else {
            image = nil
            loadFromLocator(for: nil, trackId: trackId)
            return
        }
        if let cached = KaraokeCoverArtCache.shared.image(for: url) {
            image = cached
            return
        }
        image = nil
        guard let nsURL = URL(string: url) else {
            loadFromLocator(for: url, trackId: trackId)
            return
        }
        task = URLSession.shared.dataTask(with: nsURL) { [weak self] data, _, _ in
            guard let self else { return }
            guard let data, let downloaded = UIImage(data: data),
                  (downloaded.cgImage?.width ?? 0) > 1 else {
                self.loadFromLocator(for: url, trackId: trackId)
                return
            }
            KaraokeCoverArtCache.shared.set(downloaded, for: url)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentURLString == url, self.currentTrackId == trackId else { return }
                self.image = downloaded
            }
        }
        task?.resume()
    }

    private func loadFromLocator(for urlString: String?, trackId: String? = nil) {
        // AlbumArtLocator reads MPNowPlayingInfoCenter on the main thread
        // itself when called off-main; the image assignment below must
        // still land on main, and a stale result (a newer URL has since
        // been requested) must not overwrite the new download.
        let located = AlbumArtLocator.currentAlbumArt()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentURLString == urlString, self.currentTrackId == trackId else { return }
            if let located {
                self.image = located
                writeDebugLog("[Karaoke] cover updated from Now Playing artwork for track \(trackId ?? "nil") (\(Int(located.size.width))x\(Int(located.size.height)))")
            } else {
                writeDebugLog("[Karaoke] no cover from provider URL or Now Playing — placeholder background")
            }
        }
    }
}
