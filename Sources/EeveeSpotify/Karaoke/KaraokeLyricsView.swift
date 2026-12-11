import SwiftUI
import MediaPlayer

/// LyricsNow-style custom lyrics view: a large album cover on top (portrait)
/// or on the left (landscape), title/artist + playback controls below it,
/// and the lyrics scrolling underneath — over the blurred-cover background.
///
/// Orientation comes from KaraokeSizeObserver (the hosting controller's real
/// UIKit frame, updated in viewDidLayoutSubviews) — NOT from a
/// GeometryReader. The GeometryReader kept the pre-rotation size after
/// turning the phone, so portrait stayed landscape-wide (lyrics on the
/// right, cut off) through builds #14 and #18. The observer reads the true
/// frame UIKit actually laid out, so it tracks every rotation.
@available(iOS 15.0, *)
struct KaraokeLyricsView: View {
    var onDismiss: () -> Void
    @StateObject private var model: KaraokeLyricsViewModel
    /// The cover image for this track, downloaded from the lyrics
    /// provider's cover URL (KaraokeLyricsDto.coverArtURL) with
    /// AlbumArtLocator as fallback. Shared with the blurred background.
    @StateObject private var coverLoader = KaraokeCoverArtLoader()
    @State private var showEnlargedCover = false
    @ObservedObject var sizeObserver: KaraokeSizeObserver
    private let options = UserDefaults.karaokeOptions

    init(trackId: String?, lyrics: KaraokeLyricsDto, sizeObserver: KaraokeSizeObserver, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        _model = StateObject(wrappedValue: KaraokeLyricsViewModel(trackId: trackId, lyrics: lyrics, onNoLyrics: onDismiss))
        self.sizeObserver = sizeObserver
    }

    private var screenSize: CGSize {
        let s = sizeObserver.size
        return (s.width > 0 && s.height > 0) ? s : UIScreen.main.bounds.size
    }

    private var screenWidth: CGFloat { screenSize.width }
    private var screenHeight: CGFloat { screenSize.height }
    private var isLandscape: Bool { screenWidth > screenHeight }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if KaraokeGlass.isEnabled {
                KaraokeGlassBackground().ignoresSafeArea()
            } else {
                KaraokeBackgroundView(coverLoader: coverLoader)
            }
            if let lyrics = model.lyrics {
                if isLandscape {
                    landscapeContent(lyrics: lyrics, layouts: model.layouts)
                        .id(model.trackId)
                } else {
                    portraitContent(lyrics: lyrics, layouts: model.layouts)
                        .id(model.trackId)
                }
            }
            closeButton
                .zIndex(10)
            if showEnlargedCover, let image = coverLoader.image {
                enlargedCover(image: image)
                    .zIndex(20)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { loadCover() }
        .onChange(of: model.trackId) { _ in loadCover() }
        .onChange(of: model.lyrics?.coverArtURL) { _ in loadCover() }
    }

    // MARK: - Layout

    /// Portrait (LyricsNow): big cover across the top (~50% of the height),
    /// title/artist + controls row below it, lyrics scrolling underneath,
    /// source badge floating at the bottom.
    private func portraitContent(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout]) -> some View {
        VStack(spacing: 0) {
            coverView(width: screenWidth, height: screenHeight * 0.5)
            titleRow
                .gesture(dismissDrag)
            lyricsScroll(lyrics: lyrics, layouts: layouts, width: screenWidth)
                .overlay(alignment: .bottom) { sourceBadge(lyrics: lyrics) }
        }
    }

    /// Landscape (LyricsNow): big cover on the left (~50% of the width),
    /// title/artist + controls at the top right, lyrics scrolling on the
    /// right, source badge floating at the bottom of the right column.
    private func landscapeContent(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout]) -> some View {
        HStack(spacing: 0) {
            coverView(width: screenWidth * 0.5, height: screenHeight)
            VStack(spacing: 0) {
                titleRow
                    .gesture(dismissDrag)
                lyricsScroll(lyrics: lyrics, layouts: layouts, width: screenWidth * 0.5)
                    .overlay(alignment: .bottom) { sourceBadge(lyrics: lyrics) }
            }
            .frame(width: screenWidth * 0.5)
        }
    }

    /// The big cover, full-bleed in its area. Tap it to open the enlarged
    /// preview; swipe down on it to leave the lyrics view.
    private func coverView(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            if let image = coverLoader.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.white.opacity(0.08)
                Image(systemName: "music.note")
                    .font(.system(size: 48, weight: .light))
                    .foregroundColor(.white.opacity(0.35))
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            if coverLoader.image != nil { showEnlargedCover = true }
        }
        .gesture(dismissDrag)
    }

    /// Title/artist on the left, pause / heart / more on the right — the
    /// LyricsNow header row. Title and artist are read from what Spotify
    /// published for the playing track (the same source CustomLyrics.x.swift
    /// reads for the lyrics search); the 1 Hz refresh re-reads them so the
    /// row self-corrects if Now Playing info lags the track change by a
    /// moment, and keeps the pause icon in step with playback.
    private var titleRow: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { _ in
            let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
            let title = info?[MPMediaItemPropertyTitle] as? String
            let artist = info?[MPMediaItemPropertyArtist] as? String
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    if let title = title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    if let artist = artist, !artist.isEmpty {
                        Text(artist)
                            .font(.system(size: 16, weight: .regular))
                            .foregroundColor(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                Spacer()
                HStack(spacing: 22) {
                    Button(action: KaraokeNowPlayingControls.togglePlayPause) {
                        Image(systemName: KaraokeNowPlayingControls.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Button(action: KaraokeNowPlayingControls.toggleHeart) {
                        Image(systemName: "heart")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    Button(action: KaraokeNowPlayingControls.showMore) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    private func lyricsScroll(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout], width: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            let currentMs = KaraokePlaybackTracker.shared.currentPositionMs()
            KaraokeScrollingLines(
                lyrics: lyrics,
                layouts: layouts,
                options: options,
                currentMs: currentMs,
                activeLineIndex: activeLineIndex(in: lyrics, at: currentMs),
                contentWidth: width
            )
        }
    }

    /// Which provider the lyrics came from (e.g. "QQ音乐"), as a floating
    /// pill at the bottom — the LyricsNow source badge. Hidden when the
    /// lyrics carry no provider name.
    private func sourceBadge(lyrics: KaraokeLyricsDto) -> some View {
        Group {
            if let name = lyrics.providerName, !name.isEmpty {
                Text(name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Capsule())
                    .padding(.bottom, 18)
            }
        }
    }

    /// Full-screen cover preview ("专辑放大"). Tap anywhere to dismiss.
    private func enlargedCover(image: UIImage) -> some View {
        ZStack {
            Color.black.opacity(0.92).ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .padding(28)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture { showEnlargedCover = false }
    }

    // MARK: - Exit

    /// The exit button: a 44pt solid dark circle with a white ✕, top-right
    /// with safe-area-aware padding, above everything (zIndex 10) so the
    /// scrolling lyrics can never cover it. The previous chevron on a faint
    /// 0.12-opacity circle was invisible against the lyrics background.
    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 44, height: 44)
                .background(
                    Circle()
                        .fill(Color.black.opacity(0.55))
                        .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
                )
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .padding(.trailing, 16)
    }

    /// Backup exit: a deliberate downward swipe starting on the cover or
    /// the title row leaves the view. Attached only to the non-scrolling
    /// header area so scrolling the lyrics can never dismiss by accident.
    private var dismissDrag: some Gesture {
        DragGesture()
            .onEnded { value in
                if value.translation.height > 100 && abs(value.translation.height) > abs(value.translation.width) {
                    onDismiss()
                }
            }
    }

    // MARK: - Helpers

    private func activeLineIndex(in lyrics: KaraokeLyricsDto, at currentMs: Int) -> Int? {
        guard !lyrics.lines.isEmpty else { return nil }
        for (index, line) in lyrics.lines.enumerated().reversed() {
            if currentMs >= line.startMs {
                return index
            }
        }
        return nil
    }

    private func loadCover() {
        coverLoader.load(urlString: model.lyrics?.coverArtURL)
    }
}

@available(iOS 15.0, *)
private struct KaraokeScrollingLines: View {
    let lyrics: KaraokeLyricsDto
    let layouts: [KaraokeLineLayout]
    let options: KaraokeOptions
    let currentMs: Int
    let activeLineIndex: Int?
    /// Width of the lyrics area (full screen width in portrait, the right
    /// column in landscape) — drives line width and re-centering on
    /// rotation. Comes from KaraokeSizeObserver, never a GeometryReader.
    let contentWidth: CGFloat

    private let horizontalPadding: CGFloat = 24

    var body: some View {
        let alignment = options.textAlignment.horizontalAlignment
        let flip: CGFloat = options.reversedDirection ? -1 : 1

        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: alignment, spacing: 28) {
                    Spacer().frame(height: 12)

                    ForEach(Array(layouts.enumerated()), id: \.offset) { index, layout in
                        KaraokeLineView(
                            layout: layout,
                            currentMs: currentMs,
                            isActiveLine: index == activeLineIndex,
                            availableWidth: max(0, contentWidth - horizontalPadding * 2),
                            alignment: alignment
                        )
                        .id(index)
                        .padding(.horizontal, horizontalPadding)
                        .scaleEffect(x: 1, y: flip)
                    }

                    KaraokeCreditsFooterView(lyrics: lyrics)
                        .scaleEffect(x: 1, y: flip)

                    Spacer().frame(height: 200)
                }
                .frame(maxWidth: .infinity)
            }
            .onAppear {
                guard let activeLineIndex = activeLineIndex, activeLineIndex < lyrics.lines.count else { return }
                proxy.scrollTo(activeLineIndex, anchor: .center)
            }
            .onChange(of: activeLineIndex) { newIndex in
                guard let newIndex = newIndex, newIndex < lyrics.lines.count else { return }
                // Single-curve stand-in for an overshoot scroll.
                withAnimation(.timingCurve(0.3, 1.4, 0.7, 1.0, duration: 0.8)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            // Rotation changes the lyrics area's width; re-center the active
            // line so the lyrics don't end up showing only half the screen
            // after turning the phone. The width now comes from the hosting
            // view's real frame, so this actually fires on rotation (the old
            // GeometryReader width never changed).
            // Re-center once more after the rotation animation settles, in
            // case the first scroll ran before layout finished.
            .onChange(of: contentWidth) { _ in
                guard let activeLineIndex = activeLineIndex, activeLineIndex < lyrics.lines.count else { return }
                proxy.scrollTo(activeLineIndex, anchor: .center)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    proxy.scrollTo(activeLineIndex, anchor: .center)
                }
            }
            // Flip the list and counter-flip rows; y-only so leading/trailing alignment isn't mirrored.
            .scaleEffect(x: 1, y: flip)
        }
        .environment(\.layoutDirection, lyrics.isRTL ? .rightToLeft : .leftToRight)
    }
}
