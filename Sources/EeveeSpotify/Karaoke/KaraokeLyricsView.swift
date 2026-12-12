import SwiftUI
import MediaPlayer

/// LyricsNow-style custom lyrics view, replicating the LyricsNow reference
/// (Brandy's 探故知 screenshots) exactly:
/// - Portrait: cover top ~50% showing the WHOLE image (scaledToFit — never
///   cropped, never full-screen), thin white drag handle at the top center
///   of the cover, title/artist + pause/heart/more row below the cover,
///   lyrics underneath (alignment follows the user's left/center/right
///   setting; current line large/bright/bold, others dim + blurred
///   further from the current line), source badge
///   (green checkmark + provider name) floating at the bottom.
/// - Landscape: cover left ~50% width, full height; right column with
///   title/artist + controls at top, lyrics below, badge bottom-right.
/// - Background: the SAME cover image, heavily blurred, light and soft.
///   The cover renders the background at the same time it is the visible
///   cover. An edge-color gradient (sampled from the cover's edges) sits
///   underneath as the base/fallback — never a dark placeholder gradient.
/// - Exit: drag the top-center handle (or the cover/title header) downward.
///   There is NO ✕ button (removed per Brandy) and NO tap-to-enlarge on the
///   cover (removed per Brandy; tapping the cover does nothing).
/// - Tap a lyric line to seek playback to that line's start and play.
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
    /// Header title/artist, refreshed from Now Playing info with the
    /// lyrics-lookup capture as fallback (see refreshHeader).
    @State private var headerTitle: String?
    @State private var headerArtist: String?
    /// Source badge visibility: the badge shows briefly when the view
    /// opens or the track changes, then fades out after a few seconds
    /// (Brandy: a pinned badge blocks the lyrics). Re-shown on each
    /// new track/source.
    @State private var badgeVisible = true
    @ObservedObject var sizeObserver: KaraokeSizeObserver
    /// Live options, edited from the "..." menu and persisted on change.
    /// Was a `let` snapshot, so menu/settings changes never reached the
    /// open view.
    @State private var options = UserDefaults.karaokeOptions
    /// Play/pause icon state. Refreshed every second with the header
    /// and flipped immediately on tap — reading the tracker directly
    /// in the view body never re-rendered, so the icon stayed "pause"
    /// after pausing (Brandy).
    @State private var isPlaying = KaraokeNowPlayingControls.isPlaying
    /// Optimistic target after a play/pause tap, held briefly: the tracker
    /// can lag the tap (or, before its isPaused fix, never report the
    /// pause at all), and the 0.6s/1s refresh must not flip the icon back
    /// to the pre-tap glyph while the tap is still settling. Cleared once
    /// the tracker agrees or the hold expires.
    @State private var pendingPlayTarget: Bool?
    @State private var pendingPlayUntil: Date = .distantPast
    /// Heart state: read from Spotify's own Like button when found,
    /// local toggle otherwise (see KaraokeNowPlayingControls).
    @State private var isLiked = false
    /// Optimistic target after a heart tap, held briefly like the
    /// play/pause target: the read-back from Spotify's Like button can
    /// lag the tap (or read a stale cached button instance whose state
    /// never updates), and the 0.6s/1s refresh overriding the optimistic
    /// flip with that stale value made the icon look unchanged on
    /// like/unlike (Brandy: 图标没有实心空心变化). Cleared once the
    /// read-back agrees or the hold expires.
    @State private var pendingHeartTarget: Bool?
    @State private var pendingHeartUntil: Date = .distantPast
    @State private var showMenu = false
    /// Refreshes the header title/artist once a second.
    private let headerTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    init(trackId: String?, lyrics: KaraokeLyricsDto, sizeObserver: KaraokeSizeObserver, onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
        _model = StateObject(wrappedValue: KaraokeLyricsViewModel(trackId: trackId, lyrics: lyrics, onNoLyrics: onDismiss))
        self.sizeObserver = sizeObserver
    }

    private var screenSize: CGSize {
        let s = sizeObserver.size
        return (s.width > 0 && s.height > 0) ? s : UIScreen.main.bounds.size
    }

    private var safeInsets: UIEdgeInsets { sizeObserver.insets }
    private var screenWidth: CGFloat { screenSize.width }
    private var screenHeight: CGFloat { screenSize.height }
    private var isLandscape: Bool { screenWidth > screenHeight }

    var body: some View {
        // topLeading, NOT the default center: the blurred background's
        // scaledToFill image reports a layout size LARGER than the
        // screen (aspect-fill covers the proposal), which grew this
        // ZStack past the screen width and center-aligned the whole
        // content block ~47pt to the right — pale strip down the left
        // edge, cover/title/lyrics overflowing the right, drag handle
        // off-center (Brandy #41/#44: 你找不到边吗). Pinning the stack
        // to the top-leading corner and fixing the background to the
        // exact screen size keeps every edge where the layout math
        // puts it.
        ZStack(alignment: .topLeading) {
            // The blurred-cover background. Always KaraokeBackgroundView —
            // the Liquid Glass background used to replace it entirely on
            // iOS 26+ (glass over the underlying player), which is why #35
            // showed a muddy brown wash instead of the blurred cover.
            // Landscape overscan: on-device the root layout ends one
            // bottom safe-area inset short of the screen's bottom edge
            // (black strip under cover AND lyrics column, Brandy
            // 2026-12-12 横屏下边没铺满), even with ignoresSafeArea on
            // the root — the fixed frame + clipped() here also clipped
            // the background view's own safe-area expansion. Extend the
            // landscape background one bottom inset past the layout
            // height and ignore the safe area on this layer itself, so
            // the blurred cover always reaches the bottom edge; any
            // true overshoot is cropped by the window and invisible in
            // a blurred backdrop. Portrait keeps the exact screen size.
            KaraokeBackgroundView(coverLoader: coverLoader, isLandscape: isLandscape, blurRadius: options.backgroundBlurRadius)
                .frame(width: screenWidth, height: screenHeight + (isLandscape ? safeInsets.bottom : 0))
                .clipped()
                .ignoresSafeArea(.all)
            if let lyrics = model.lyrics {
                if isLandscape {
                    landscapeContent(lyrics: lyrics, layouts: model.layouts)
                        .id(model.trackId)
                } else {
                    portraitContent(lyrics: lyrics, layouts: model.layouts)
                        .id(model.trackId)
                }
            } else if model.isLoading {
                // Track changed, new lyrics still fetching: show a
                // loading state (with the new song's header, refreshed
                // every second) instead of the previous song's lyrics
                // or a bare background.
                VStack(spacing: 16) {
                    Spacer()
                    if let headerTitle {
                        Text(headerTitle)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                    }
                    if let headerArtist {
                        Text(headerArtist)
                            .font(.system(size: 16))
                            .foregroundColor(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    Text("karaoke_loading_lyrics".localized)
                        .font(.system(size: 15))
                        .foregroundColor(.white.opacity(0.7))
                    Spacer()
                }
                .frame(width: screenWidth, height: screenHeight)
                .padding(.horizontal, 32)
            }
        }
        // Full-bleed: layout uses the true screen size and pads content
        // by the safe area insets itself. Without this, SwiftUI insets
        // the root by the safe area while the layout is sized to the
        // full screen, so content overflows in BOTH orientations
        // (Brandy #39: 横屏竖屏都溢出屏幕).
        .ignoresSafeArea(.all)
        .preferredColorScheme(.dark)
        .onAppear { loadCover(); refreshHeader(); refreshControlStates(); showBadgeTemporarily() }
        .onReceive(coverLoader.$image) { image in
            // Edge-alignment evidence for the debug log: exact screen
            // size, safe insets, and cover aspect the layout used.
            let img = image.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "none"
            writeDebugLog("[Karaoke] layout screen=\(Int(screenWidth))x\(Int(screenHeight)) insets t=\(Int(safeInsets.top)) l=\(Int(safeInsets.left)) b=\(Int(safeInsets.bottom)) r=\(Int(safeInsets.right)) cover=\(img) landscape=\(isLandscape)")
        }
        .onChange(of: sizeObserver.size) { _ in
            // Rotation evidence: the cover-image log above only fires
            // when a cover loads, so a landscape layout never reached
            // the log (横屏底部黑条排查时无横屏 layout 记录).
            writeDebugLog("[Karaoke] layout resize screen=\(Int(screenWidth))x\(Int(screenHeight)) insets t=\(Int(safeInsets.top)) l=\(Int(safeInsets.left)) b=\(Int(safeInsets.bottom)) r=\(Int(safeInsets.right)) landscape=\(isLandscape)")
        }
        .onChange(of: model.trackId) { _ in
            loadCover(); refreshHeader(); showBadgeTemporarily()
            // New track: drop any optimistic heart hold and the cached
            // Like button (Spotify may swap the instance per track, and
            // a stale cached one keeps reporting the old track's state),
            // then read the real liked state for this track.
            pendingHeartTarget = nil
            KaraokeNowPlayingControls.invalidateHeartButtonCache()
            refreshControlStates()
        }
        .onChange(of: model.lyrics?.coverArtURL) { _ in loadCover() }
        .onReceive(headerTimer) { _ in refreshHeader(); refreshControlStates() }
        .sheet(isPresented: $showMenu) {
            // Medium detent first: lyrics stay visible above the menu
            // so background-blur/font-size drags preview live instead
            // of behind a full-screen sheet. presentationDetents is
            // iOS 16+; deployment target is lower, so older systems
            // fall back to a full-screen sheet (same menu).
            if #available(iOS 16.0, *) {
                KaraokeLyricsMenuView(options: $options)
                    .presentationDetents([.medium, .large])
            } else {
                KaraokeLyricsMenuView(options: $options)
            }
        }
        .onChange(of: options) { newOptions in
            UserDefaults.karaokeOptions = newOptions
        }
        .onChange(of: options.simplifyChinese) { _ in
            model.refreshDisplayCopy()
            refreshHeader()
        }
    }

    /// Shows the source badge, then fades it out after ~4 seconds so it
    /// never sits on top of the lyrics. Called on open and on each track
    /// change.
    private func showBadgeTemporarily() {
        badgeVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            withAnimation(.easeOut(duration: 0.6)) { badgeVisible = false }
        }
    }

    // MARK: - Layout

    /// Portrait (LyricsNow): big cover across the top (~50% of the height),
    /// title/artist + controls row below it, lyrics scrolling underneath,
    /// source badge floating at the bottom.
    /// The cover's size from the real image aspect (square until the
    /// image loads). Portrait: width is EXACTLY the screen width —
    /// flush left/right/top, whole image, height follows the aspect.
    /// Landscape: height is the screen height minus a 12pt top gap
    /// (top edge pressed against the screen edge otherwise) — flush
    /// left/bottom, whole image, width follows the aspect (capped
    /// only if a very wide image would leave no room for lyrics).
    /// No fitted-inside-a-box sizing: a height-bound fit in portrait
    /// (or width-bound in landscape) leaves the cover narrower than
    /// the screen with background showing at the edge (Brandy #44).
    private var coverAspect: CGFloat {
        let imageSize = coverLoader.image?.size ?? CGSize(width: 1, height: 1)
        return max(imageSize.height, 1) / max(imageSize.width, 1)
    }

    private func portraitContent(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout]) -> some View {
        // Cover flush full-width at the top; title row and lyrics
        // share the same width, same 20pt margins.
        let coverHeight = screenWidth * coverAspect
        return VStack(alignment: .leading, spacing: 0) {
            portraitCoverView(width: screenWidth, height: coverHeight)
            titleRow
                .frame(width: screenWidth)
                .gesture(dismissDrag)
            lyricsScroll(lyrics: lyrics, layouts: layouts, width: screenWidth)
                .frame(width: screenWidth)
                .padding(.bottom, safeInsets.bottom)
                .overlay(alignment: .bottom) { sourceBadge(lyrics: lyrics).allowsHitTesting(false) }
        }
        .frame(width: screenWidth, height: screenHeight, alignment: .topLeading)
    }

    /// Landscape (LyricsNow): big cover on the left (~50% of the width),
    /// title/artist + controls at the top right, lyrics scrolling on the
    /// right, source badge floating at the bottom of the right column.
    private func landscapeContent(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout]) -> some View {
        // Cover flush on the left and bottom, with a small top gap:
        // at exactly screen height the cover's top edge sat pressed
        // against the screen's top edge and the art's top text looked
        // clipped (Brandy #49 landscape: 左边封面上边有点压边). The
        // 12pt gap shows the blurred background above the cover, the
        // whole image stays visible, and the drag handle (overlay on
        // the cover's top) moves down with it. The lyrics column
        // takes exactly the remaining width. Only a very wide image
        // (width would leave < 240pt for lyrics) scales down further,
        // keeping the whole image visible.
        let coverTopGap: CGFloat = 12
        // Full-bleed height: one bottom safe-area inset past the
        // layout height, matching the background overscan — the root
        // layout stops that inset short of the bottom edge in
        // landscape (black strip under the cover and the lyrics
        // column, Brandy 横屏下边没铺满), so cover and column scrim
        // extend through it to sit flush with the screen's bottom.
        // The lyrics text itself keeps its safe-area padding below.
        let fullHeight = screenHeight + safeInsets.bottom
        var coverHeight = max(0, fullHeight - coverTopGap)
        var coverWidth = coverHeight / coverAspect
        let maxCoverWidth = max(0, screenWidth - 240)
        if coverWidth > maxCoverWidth {
            coverWidth = maxCoverWidth
            coverHeight = coverWidth * coverAspect
        }
        let columnWidth = max(0, screenWidth - coverWidth)
        return HStack(alignment: .top, spacing: 0) {
            landscapeCoverView(width: coverWidth, height: coverHeight)
                .frame(width: coverWidth, height: fullHeight, alignment: .bottomLeading)
            // The right column is a full-height panel: its scrim
            // background fills the column edge-to-edge (top/bottom/
            // right flush). Safe-area insets pad only the TEXT inside
            // it — the old layout padded the lyrics scroll view itself
            // by the bottom/right insets, which shrank its scrim
            // background short of the bottom and right edges and left
            // a differently-coloured strip below the panel (Brandy
            // #49 landscape). The column also gets an explicit full
            // height instead of sizing to its content.
            VStack(spacing: 0) {
                titleRow
                    // Landscape top inset is 0, so without this the
                    // title row sits clipped against the top edge.
                    .padding(.top, max(safeInsets.top, 12))
                    .gesture(dismissDrag)
                lyricsScroll(lyrics: lyrics, layouts: layouts, width: columnWidth - safeInsets.right, showScrim: false)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottom) {
                        sourceBadge(lyrics: lyrics)
                            .padding(.bottom, safeInsets.bottom)
                            .allowsHitTesting(false)
                    }
            }
            .padding(.trailing, safeInsets.right)
            // Lyrics text keeps the bottom safe area: the column
            // frame/scrim extend to fullHeight (flush with the
            // screen's bottom edge), but the scroll area and badge
            // stop one bottom inset above it, where they sat before.
            .padding(.bottom, safeInsets.bottom)
            .frame(width: columnWidth, height: fullHeight, alignment: .top)
            .background(landscapeLyricsScrim)
        }
        .frame(width: screenWidth, height: fullHeight, alignment: .topLeading)
    }

    /// The cover image itself — the ONLY part portrait and landscape
    /// share. Edge feathering and borders are rendered separately per
    /// orientation below (Brandy: 竖屏和横屏要单独渲染，不能共用，边框也是):
    /// the old shared 14% linear fade + shared vertical scrim left a hard
    /// horizontal seam under the portrait cover and a hard vertical seam
    /// right of the landscape cover.
    private var coverImage: some View {
        ZStack {
            if let image = coverLoader.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.white.opacity(0.08)
                Image(systemName: "music.note")
                    .font(.system(size: 48, weight: .light))
                    .foregroundColor(.white.opacity(0.35))
            }
        }
    }

    /// Portrait cover: flush top/left/right (no border on the flush
    /// sides), bottom edge feathered into the blurred background over
    /// the last 34% of the cover height with a multi-stop smoothstep
    /// ease (alpha sampled from 1 - (3t² - 2t³), so the fade starts
    /// and ends with near-zero slope — no visible band where it
    /// begins, no kink where it meets the background). The previous
    /// 24% feather still showed the seam on-device (牡丹亭 portrait),
    /// and its 1pt white hairline highlight along the bottom edge
    /// read as a hard line exactly at the seam, so the highlight is
    /// removed entirely: with a feather this long, any border line
    /// only reintroduces the edge the feather exists to dissolve.
    private func portraitCoverView(width: CGFloat, height: CGFloat) -> some View {
        coverImage
            .frame(width: width, height: height)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.66),
                        .init(color: .black.opacity(0.92), location: 0.72),
                        .init(color: .black.opacity(0.71), location: 0.78),
                        .init(color: .black.opacity(0.50), location: 0.83),
                        .init(color: .black.opacity(0.29), location: 0.88),
                        .init(color: .black.opacity(0.16), location: 0.915),
                        .init(color: .black.opacity(0.06), location: 0.95),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .contentShape(Rectangle())
            .overlay(alignment: .top) { dragHandleZone }
            .gesture(dismissDrag)
    }

    /// Landscape cover: flush left/bottom (no border there), right edge
    /// feathered horizontally into the lyrics column over the last 32%
    /// of the cover width with the same multi-stop smoothstep ease as
    /// portrait (the previous 22% feather still showed the seam
    /// on-device, 牡丹亭 landscape), top edge softened too (the 12pt
    /// top gap otherwise shows a hard top line against the blurred
    /// background). The 1pt white hairline highlight on the right edge
    /// is removed for the same reason as portrait's: it drew a hard
    /// vertical line exactly at the seam. No vertical bottom fade —
    /// that is portrait-only.
    private func landscapeCoverView(width: CGFloat, height: CGFloat) -> some View {
        coverImage
            .frame(width: width, height: height)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.68),
                        .init(color: .black.opacity(0.92), location: 0.735),
                        .init(color: .black.opacity(0.73), location: 0.79),
                        .init(color: .black.opacity(0.50), location: 0.84),
                        .init(color: .black.opacity(0.27), location: 0.89),
                        .init(color: .black.opacity(0.14), location: 0.925),
                        .init(color: .black.opacity(0.04), location: 0.96),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .leading, endPoint: .trailing
                )
            )
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.25), location: 0),
                        .init(color: .black, location: 0.07),
                        .init(color: .black, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
            .contentShape(Rectangle())
            .overlay(alignment: .top) { dragHandleZone }
            .gesture(dismissDrag)
    }

    /// Thin white drag handle at the top center of the cover (LyricsNow).
    /// Dragging it downward dismisses the view — the only exit. The zone
    /// is full-width and generously tall so the handle is easy to grab.
    private var dragHandleZone: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.9))
                .frame(width: 36, height: 5)
                .padding(.top, 10 + (isLandscape ? 0 : safeInsets.top))
                .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(dismissDrag)
    }

    /// Title/artist on the left, pause / heart / more on the right — the
    /// LyricsNow header row. The row is a plain HStack that always renders
    /// its three buttons; the title/artist text comes from @State refreshed
    /// by refreshHeader() (Now Playing info first, lyrics-lookup capture
    /// as fallback), so the row can never be empty even if Now Playing
    /// info lags the track change. The heart is filled white, as in
    /// LyricsNow.
    ///
    /// The row sits directly on the blurred-cover background, which for a
    /// light cover (e.g. the pale-pink G.E.M. art) is nearly white — white
    /// text and icons on it are invisible, which is why the row looked
    /// missing on #36. A dark scrim behind the row (the lyrics area has
    /// its own scrim, but it does not reach up here) makes the white
    /// text/icons read on any cover. Text also carries a soft shadow as
    /// a second layer of readability.
    // Header glow matching the active lyric line's peak word glow
    /// (KaraokeWordView at glow = 1): same light-blue halo colour and
    // opacity cap, radius scaled by font size (0.3em CJK / 0.4em
    // otherwise), both driven by the user's glow-intensity setting —
    // 0 turns the header glow off with the lyrics'. Read from the
    // live @State options so menu slider drags preview immediately.
    private var headerGlowColor: Color {
        Color(red: 0.47, green: 0.75, blue: 1.0)
            .opacity(min(1, 0.55 * max(0, options.glowIntensity)))
    }

    private func headerGlowRadius(fontSize: CGFloat, text: String) -> CGFloat {
        fontSize * (text.containsCJK ? 0.3 : 0.4) * CGFloat(max(0, options.glowIntensity))
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let title = headerTitle, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                        .shadow(color: headerGlowColor, radius: headerGlowRadius(fontSize: 22, text: title))
                        .lineLimit(1)
                }
                if let artist = headerArtist, !artist.isEmpty {
                    Text(artist)
                        .font(.system(size: 16, weight: .regular))
                        .foregroundColor(.white.opacity(0.85))
                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                        .shadow(color: headerGlowColor, radius: headerGlowRadius(fontSize: 16, text: artist))
                        .lineLimit(1)
                }
            }
            Spacer()
            HStack(spacing: 22) {
                Button(action: {
                    // Only flip the icon when a toggle actually fired, to
                    // the target state it fired towards (paused shows the
                    // play glyph, playing shows the pause glyph).
                    if let target = KaraokeNowPlayingControls.togglePlayPause(currentIconPlaying: isPlaying) {
                        isPlaying = target
                        pendingPlayTarget = target
                        pendingPlayUntil = Date().addingTimeInterval(2.5)
                        writeDebugLog("[Karaoke] play icon -> \(target ? "pause.fill (playing)" : "play.fill (paused)") trackerPlaying=\(KaraokeNowPlayingControls.isPlaying)")
                        // Settle on the tracker's real state shortly
                        // after, and again once the optimistic hold ends.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { refreshControlStates() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { refreshControlStates() }
                    }
                }) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                        .frame(width: 44, height: 44)
                }
                Button(action: {
                    // Flip optimistically only when Spotify's Like button
                    // was actually tapped, and hold that flip briefly:
                    // the read-back can lag the tap (or come from a stale
                    // cached button), and letting the 0.6s/1s refresh
                    // override the flip with the pre-tap value made the
                    // icon look unchanged. A no-match tap (dumped to the
                    // log) must not fake a liked state.
                    let before = isLiked
                    if KaraokeNowPlayingControls.toggleHeart() {
                        isLiked.toggle()
                        pendingHeartTarget = isLiked
                        pendingHeartUntil = Date().addingTimeInterval(2.5)
                        writeDebugLog("[Karaoke] heart icon \(before ? "heart.fill" : "heart") -> \(isLiked ? "heart.fill (liked)" : "heart (not liked)") on tap; readback raw: \(KaraokeNowPlayingControls.heartStateDescription())")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { refreshControlStates() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { refreshControlStates() }
                    } else {
                        writeDebugLog("[Karaoke] heart tap no-op, icon stays \(before ? "heart.fill" : "heart")")
                    }
                }) {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                        .frame(width: 44, height: 44)
                }
                Button(action: { showMenu = true }) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                        .frame(width: 44, height: 44)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        // NO scrim background: the dark gradient rectangle rendered as a
        // grey wide strip between cover and lyrics (Brandy #39:
        // 竖版有灰色宽条) and broke the cover/background blend. White
        // text/icons carry a strong shadow instead, directly on the
        // blurred cover, as in LyricsNow.
    }

    /// Portrait scrim: vertical, fading in below the title row and back
    /// out at the bottom so neither the top nor the bottom edge of the
    /// lyrics area shows a hard horizontal line against the background.
    /// The fade-in is stretched to match the cover's longer 34%
    /// feather above it: the scrim now reaches only 0.08 by 18% and
    /// its ~0.20 plateau at 45–75%, so the whole cover→title→lyrics
    /// column darkens as one continuous ramp instead of the scrim
    /// stepping in right under the title row and drawing a second
    /// seam below the feather. Peak strength is essentially unchanged
    /// (0.22 → 0.20), so lyric readability holds; the title row keeps
    /// relying on its text shadow, as before (a scrim rectangle behind
    /// it rendered as a grey strip, Brandy #39).
    private var portraitLyricsScrim: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Color.black.opacity(0.0), location: 0),
                .init(color: Color.black.opacity(0.08), location: 0.18),
                .init(color: Color.black.opacity(0.18), location: 0.45),
                .init(color: Color.black.opacity(0.20), location: 0.75),
                .init(color: Color.black.opacity(0.10), location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    /// Landscape scrim: HORIZONTAL — fades in from the cover's feathered
    /// right edge so the column blends out of the cover, then holds.
    /// The old shared vertical scrim darkened the column top-to-bottom
    /// and left the cover/column seam hard (Brandy: 横屏歌词左边过渡不自然).
    /// The fade-in is stretched to continue the cover's longer 32%
    /// feather: still 0 exactly at the seam (any floor there would
    /// step against the feather's transparent end and redraw the
    /// seam), only 0.07 by 16% of the column, plateau 0.20 from 65%.
    /// Cover feather + scrim ramp now form one continuous transition
    /// instead of the scrim darkening quickly right where the cover
    /// finishes fading. Plateau strength is unchanged, so lyric
    /// readability holds.
    /// A vertical top fade is masked over it as well (Brandy:
    /// 横屏右侧上边羽化加大一点): the scrim eases in over the top 18%
    /// of the column instead of meeting the top edge at full strength.
    /// The mask floor stays at 45% so the title row above the lyrics
    /// keeps most of its backing — the feather softens the scrim's top
    /// edge, it does not strip the header's readability layer.
    private var landscapeLyricsScrim: some View {
        LinearGradient(
            stops: [
                .init(color: Color.black.opacity(0.0), location: 0),
                .init(color: Color.black.opacity(0.07), location: 0.16),
                .init(color: Color.black.opacity(0.15), location: 0.38),
                .init(color: Color.black.opacity(0.20), location: 0.65),
                .init(color: Color.black.opacity(0.20), location: 1),
            ],
            startPoint: .leading, endPoint: .trailing
        )
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.45), location: 0),
                    .init(color: .black.opacity(0.75), location: 0.10),
                    .init(color: .black, location: 0.18),
                    .init(color: .black, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        )
    }

    /// Portrait lyrics edge mask: lines fade out at the top and bottom
    /// of the scroll area instead of being cut by a hard edge.
    private var portraitLyricsEdgeMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.08),
                .init(color: .black, location: 0.92),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    /// Landscape lyrics edge mask: lines fade in from the left (cover
    /// side). No bottom fade — that is portrait-only rendering.
    private var landscapeLyricsEdgeMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.10),
                .init(color: .black, location: 1),
            ],
            startPoint: .leading, endPoint: .trailing
        )
    }

    /// Landscape lyrics TOP mask (Brandy: 横屏右侧上边羽化加大一点):
    /// lines scrolling up under the title row fade out over the top
    /// 16% of the scroll area with a multi-stop ease, instead of
    /// being cut by the scroll area's hard top edge right below the
    /// header. Applied as a second mask over the left-edge mask (the
    /// two intersect). It masks only the lyrics scroll view, which
    /// sits below the title row, so the header stays fully sharp.
    private var landscapeLyricsTopMask: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black.opacity(0.45), location: 0.06),
                .init(color: .black.opacity(0.85), location: 0.11),
                .init(color: .black, location: 0.16),
                .init(color: .black, location: 1),
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    private func lyricsScroll(lyrics: KaraokeLyricsDto, layouts: [KaraokeLineLayout], width: CGFloat, showScrim: Bool = true) -> some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
            // Global sync offset from the "..." menu: positive shifts
            // the lyric clock forward (lines light up earlier). Applies
            // to the active line and every word's progress alike.
            let currentMs = KaraokePlaybackTracker.shared.currentPositionMs()
                + Int(options.syncOffsetSeconds * 1000)
            KaraokeScrollingLines(
                lyrics: lyrics,
                layouts: layouts,
                options: options,
                currentMs: currentMs,
                activeLineIndex: activeLineIndex(in: lyrics, at: currentMs),
                contentWidth: width,
                onTapLine: { startMs in
                    KaraokeNowPlayingControls.seek(toMs: startMs - Int(options.syncOffsetSeconds * 1000))
                }
            )
        }
        .background {
            if showScrim {
                portraitLyricsScrim
            }
        }
        // Edge feathering, rendered per orientation: portrait fades
        // top+bottom; landscape fades the left (cover) edge AND the
        // top edge under the title row — two sequential masks, which
        // intersect, so a line near the top-left corner fades on both.
        .mask(isLandscape ? AnyView(landscapeLyricsEdgeMask) : AnyView(portraitLyricsEdgeMask))
        .mask(isLandscape ? AnyView(landscapeLyricsTopMask) : AnyView(Color.black))
    }

    /// Which provider the lyrics came from (e.g. "QQ音乐"), as a floating
    /// pill at the bottom — the LyricsNow source badge, with its green
    /// checkmark. Hidden when the lyrics carry no provider name, and
    /// auto-hidden a few seconds after open / track change (badgeVisible)
    /// so it never sits on top of the lyrics (Brandy).
    private func sourceBadge(lyrics: KaraokeLyricsDto) -> some View {
        Group {
            if badgeVisible, let name = lyrics.providerName, !name.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.green))
                    Text(name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.3))
                .clipShape(Capsule())
                .padding(.bottom, 18)
            }
        }
    }

    // MARK: - Exit

    /// The only exit: a deliberate downward swipe starting on the drag
    /// handle, the cover, or the title row. Attached only to the header
    /// area so scrolling the lyrics can never dismiss by accident.
    private var dismissDrag: some Gesture {
        DragGesture()
            .onEnded { value in
                if value.translation.height > 60 && abs(value.translation.height) > abs(value.translation.width) {
                    PlayerHaptics.impact()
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

    /// Header title/artist: live Now Playing info first; if it is nil or
    /// stale for this track, the title/artist the lyrics lookup captured
    /// for this track (V91TrackMetadataCapture). Never clears a value it
    /// already has, so the row cannot go blank mid-song. Displayed in
    /// Simplified Chinese (Brandy: Traditional auto-converts to Simplified).
    private func refreshControlStates() {
        let trackerPlaying = KaraokeNowPlayingControls.isPlaying
        if let target = pendingPlayTarget, Date() < pendingPlayUntil {
            if trackerPlaying == target {
                pendingPlayTarget = nil
                if isPlaying != target {
                    isPlaying = target
                    writeDebugLog("[Karaoke] play icon settled -> \(target ? "pause.fill (playing)" : "play.fill (paused)") trackerPlaying=\(trackerPlaying)")
                }
            } else {
                // Tracker still reports the pre-tap state: keep the
                // tapped-to glyph instead of flipping back.
                if isPlaying != target { isPlaying = target }
                writeDebugLog("[Karaoke] play icon held at \(target ? "pause.fill (playing)" : "play.fill (paused)"); trackerPlaying=\(trackerPlaying) disagrees (recent tap)")
            }
        } else {
            pendingPlayTarget = nil
            if isPlaying != trackerPlaying {
                isPlaying = trackerPlaying
                writeDebugLog("[Karaoke] play icon -> \(trackerPlaying ? "pause.fill (playing)" : "play.fill (paused)") from trackerPlaying=\(trackerPlaying)")
            }
        }
        refreshHeartState()
    }

    /// Heart icon state, mirroring the play/pause optimistic hold: within
    /// the hold after a tap, a disagreeing read-back does not flip the
    /// icon back (it is logged with its raw values instead, and the
    /// cached button is dropped and re-searched once in case Spotify
    /// swapped the instance and the cache is reporting a stale state).
    /// Outside the hold the read-back wins, so opening the view, track
    /// changes and likes made elsewhere still sync the icon.
    private func refreshHeartState() {
        let readback = KaraokeNowPlayingControls.heartIsLiked()
        if let target = pendingHeartTarget, Date() < pendingHeartUntil {
            if readback == target {
                pendingHeartTarget = nil
                if isLiked != target { isLiked = target }
                writeDebugLog("[Karaoke] heart icon settled -> \(target ? "heart.fill (liked)" : "heart (not liked)"); readback raw: \(KaraokeNowPlayingControls.heartStateDescription())")
                return
            }
            // Disagreement during the hold: maybe the cached button is a
            // stale instance. Drop it and re-read from a fresh match.
            KaraokeNowPlayingControls.invalidateHeartButtonCache()
            let fresh = KaraokeNowPlayingControls.heartIsLiked()
            if fresh == target {
                pendingHeartTarget = nil
                if isLiked != target { isLiked = target }
                writeDebugLog("[Karaoke] heart icon settled -> \(target ? "heart.fill (liked)" : "heart (not liked)") after re-search; readback raw: \(KaraokeNowPlayingControls.heartStateDescription())")
                return
            }
            if isLiked != target { isLiked = target }
            writeDebugLog("[Karaoke] heart icon held at \(target ? "heart.fill (liked)" : "heart (not liked)"); readback=\(String(describing: fresh)) disagrees (recent tap); readback raw: \(KaraokeNowPlayingControls.heartStateDescription())")
            return
        }
        pendingHeartTarget = nil
        if let liked = readback, liked != isLiked {
            isLiked = liked
            writeDebugLog("[Karaoke] heart icon -> \(liked ? "heart.fill (liked)" : "heart (not liked)") from Spotify Like button; readback raw: \(KaraokeNowPlayingControls.heartStateDescription())")
        }
    }

    private func refreshHeader() {
        // Header follows the same 繁转简 menu toggle as the lyrics.
        let simplify = options.simplifyChinese
        if let info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
            let t = info[MPMediaItemPropertyTitle] as? String
            let a = info[MPMediaItemPropertyArtist] as? String
            if let t, !t.isEmpty { headerTitle = simplify ? t.simplifiedChinese : t }
            if let a, !a.isEmpty { headerArtist = simplify ? a.simplifiedChinese : a }
            if headerTitle != nil, headerArtist != nil { return }
        }
        // Captured metadata: exact track match, or no track id known yet
        // (first open before the observer reports one) — the capture is
        // then the only header source and the row must not stay blank.
        if model.trackId == nil || capturedTrackId == model.trackId {
            if let t = capturedTrackTitle, !t.isEmpty { headerTitle = simplify ? t.simplifiedChinese : t }
            if let a = capturedArtistName, !a.isEmpty { headerArtist = simplify ? a.simplifiedChinese : a }
        }
    }

    private func loadCover() {
        coverLoader.load(urlString: model.lyrics?.coverArtURL, trackId: model.trackId)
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
    /// Tap-to-seek: called with a line's start timestamp (ms) when the
    /// user taps that line.
    let onTapLine: (Int) -> Void

    /// Line briefly highlighted after a tap-to-seek, so the tap has
    /// visible feedback before playback/scroll catch up.
    @State private var tappedLineIndex: Int? = nil

    private let horizontalPadding: CGFloat = 20

    var body: some View {
        // Alignment follows the user's setting (left/center/right) —
        // Brandy: "左对齐你不用管，可以自行设置居中或者右对齐".
        // The 7251618 hard-coded .leading was wrong; the setting rules.
        let alignment = options.textAlignment.horizontalAlignment
        let flip: CGFloat = options.reversedDirection ? -1 : 1

        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: alignment, spacing: 28) {
                    Spacer().frame(height: 12)

                    ForEach(Array(layouts.enumerated()), id: \.offset) { index, layout in
                        // No active line yet (playback position unknown —
                        // e.g. first open before the player observer has
                        // reported a position, or the intro before the
                        // first line): do NOT push every line to max
                        // dim. The old 999 sentinel made all lines
                        // 0.40 opacity, which on the light
                        // blurred-cover background is effectively
                        // invisible — the "no lyrics on first open"
                        // report. Treat them as adjacent lines instead.
                        let distance = activeLineIndex.map { abs(index - $0) } ?? 1
                        KaraokeLineView(
                            layout: layout,
                            currentMs: currentMs,
                            isActiveLine: index == activeLineIndex,
                            distanceFromActive: distance,
                            availableWidth: max(0, contentWidth - horizontalPadding * 2),
                            alignment: alignment,
                            fontScale: options.fontScale,
                            blurIntensity: options.blurIntensity,
                            inactiveOpacity: options.inactiveOpacity,
                            glowIntensity: options.glowIntensity,
                            translation: options.showTranslation && index < lyrics.lines.count
                                ? lyrics.lines[index].translation
                                : nil
                        )
                        .id(index)
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.white.opacity(tappedLineIndex == index ? 0.16 : 0))
                        )
                        .contentShape(Rectangle())
                        .scaleEffect(x: 1, y: flip)
                        // simultaneousGesture, not onTapGesture: inside
                        // the ScrollView a plain tap gesture competes
                        // with the scroll pan and can be swallowed /
                        // delayed until it reads as "no tap-to-seek"
                        // (Brandy 2026-12-12). TapGesture still fails
                        // on drag movement, so scrolling is unaffected.
                        .simultaneousGesture(TapGesture().onEnded {
                            guard index < lyrics.lines.count else { return }
                            let startMs = max(0, lyrics.lines[index].startMs)
                            writeDebugLog("[Karaoke] lyric line tapped index=\(index) startMs=\(startMs)")
                            tappedLineIndex = index
                            onTapLine(startMs)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                                if tappedLineIndex == index { tappedLineIndex = nil }
                            }
                        })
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
