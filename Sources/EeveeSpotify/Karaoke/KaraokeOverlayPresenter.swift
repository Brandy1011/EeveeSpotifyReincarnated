import UIKit
import SwiftUI

final class KaraokeSizeObserver: ObservableObject {
    @Published var size: CGSize
    /// Safe area insets of the hosting view. The lyrics view lays out
    /// full-bleed (ignoresSafeArea) and pads content by these insets, so
    /// nothing overflows under the Dynamic Island / home indicator in
    /// either orientation (Brandy #39: 横屏竖屏都溢出屏幕).
    @Published var insets: UIEdgeInsets = .zero

    init(size: CGSize = UIScreen.main.bounds.size) {
        self.size = size
    }
}

final class KaraokeOverlayPresenter {
    private(set) static var isPresented = false

    static func present() {
        guard !isPresented else { return }
        guard UserDefaults.karaokeOptions.enabled, UserDefaults.lyricsSource.supportsCustomLyricsView else {
            writeDebugLog("[Karaoke] present() skipped: custom lyrics view disabled in settings or unsupported by the lyrics source")
            return
        }
        guard #available(iOS 15.0, *) else {
            writeDebugLog("[Karaoke] present() skipped: requires iOS 15+")
            return
        }
        guard let host = topVC() else {
            writeDebugLog("[Karaoke] present() called but no top view controller found")
            return
        }
        guard let trackId = KaraokePlaybackTracker.shared.currentTrackId(),
              let lyrics = KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) else {
            writeDebugLog("[Karaoke] present() called but no karaoke (Syllable) data available for current track")
            return
        }

        let sizeObserver = KaraokeSizeObserver()
        let view = KaraokeLyricsView(trackId: trackId, lyrics: lyrics, sizeObserver: sizeObserver, onDismiss: {
            guard isPresented else { return }
            isPresented = false
            topVC()?.dismiss(animated: true)
        })
        let hosting = KaraokeHostingController(rootView: view, sizeObserver: sizeObserver)
        hosting.overrideUserInterfaceStyle = .dark
        let glass = KaraokeGlass.isEnabled
        hosting.modalPresentationStyle = glass ? .overFullScreen : .fullScreen
        hosting.view.backgroundColor = glass ? .clear : .black
        // Landscape layout overscans one bottom safe-area inset past
        // the layout height so the background/cover reach the screen's
        // bottom edge (black strip otherwise, Brandy 横屏下边没铺满);
        // if the hosting view's own bounds are what stops short, its
        // clipping must not cut that overscan off.
        hosting.view.clipsToBounds = false

        isPresented = true
        host.present(hosting, animated: true)
    }

    static func isAvailableForCurrentTrack() -> Bool {
        guard UserDefaults.karaokeOptions.enabled, UserDefaults.lyricsSource.supportsCustomLyricsView else { return false }
        guard let trackId = KaraokePlaybackTracker.shared.currentTrackId() else { return false }
        return KaraokeLyricsStore.shared.lyrics(forTrackId: trackId) != nil
    }

    private static func topVC() -> UIViewController? {
        var top = WindowHelper.shared.rootViewController
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}

@available(iOS 15.0, *)
final class KaraokeHostingController<Content: View>: UIHostingController<Content> {
    private let sizeObserver: KaraokeSizeObserver

    init(rootView: Content, sizeObserver: KaraokeSizeObserver) {
        self.sizeObserver = sizeObserver
        super.init(rootView: rootView)
    }

    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return .allButUpsideDown
    }

    override var shouldAutorotate: Bool { true }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let s = view.bounds.size
        let i = view.safeAreaInsets
        guard s.width > 0, s.height > 0,
              s != sizeObserver.size || i != sizeObserver.insets else { return }
        DispatchQueue.main.async {
            self.sizeObserver.size = s
            self.sizeObserver.insets = i
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            var f = self.view.frame
            f.size = size
            self.view.frame = f
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        })
    }
}
