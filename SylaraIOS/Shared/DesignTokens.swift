import CoreGraphics
import SwiftUI

/// Shared visual constants.
///
/// Before this existed, spacing, corner radii and font sizes were written as
/// literals at each call site: horizontal insets of 14, 18 and 22 across three
/// screens for the same kind of content, five different circular button sizes,
/// and 62 fixed `.system(size:)` fonts that ignored the user's text size
/// setting. Everything is centralised here so the screens agree with each other
/// and respond to Dynamic Type.
enum Sp {
    /// 4pt rhythm. Named after the size, not the position, so it is obvious
    /// which token to reach for.
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16
    static let xl: CGFloat = 20
    static let xxl: CGFloat = 24
    static let xxxl: CGFloat = 32

    /// Horizontal inset for page content. Every list and grid uses this so their
    /// leading edges line up when switching between them.
    static let gutter: CGFloat = 16
    /// Inset used by the player screens, which breathe a little more.
    static let playerGutter: CGFloat = 22
}

enum Rd {
    static let chip: CGFloat = 10
    static let card: CGFloat = 14
    static let panel: CGFloat = 18
    static let sheet: CGFloat = 20
    static let artwork: CGFloat = 12
    static let artworkLarge: CGFloat = 26
}

/// A minimum comfortable hit target, per the Human Interface Guidelines.
enum Hit {
    static let minimum: CGFloat = 44
}

enum Ty {
    /// Decorative symbols (empty-state and artwork glyphs) are the one place a
    /// fixed size is still appropriate, because they scale with their container
    /// rather than with text.
    static let emptyStateIcon = Font.system(size: 42, weight: .medium)

    static let pageTitle = Font.title2.weight(.bold)
    static let sectionTitle = Font.headline
    static let rowTitle = Font.subheadline.weight(.semibold)
    static let rowSubtitle = Font.caption
    static let caption = Font.caption
    static let caption2 = Font.caption2
    /// Numeric readouts such as the elapsed time.
    static let numeric = Font.footnote.weight(.semibold).monospacedDigit()
    static let toast = Font.subheadline.weight(.semibold)
    static let badge = Font.caption2.weight(.semibold)
}

enum LayoutMetrics {
    /// Fallback height of the mini player bar, used before the tab bar has been
    /// measured and for the scroll insets that have to clear it. At runtime the
    /// real height comes from the tab bar (a few points shorter than it).
    static let miniPlayerHeight: CGFloat = 56
    static let miniPlayerBottomPadding: CGFloat = 4
    static let miniPlayerTotalHeight = miniPlayerHeight + miniPlayerBottomPadding

    /// Leading inset for a separator inside a song row: the gutter, the artwork
    /// column and the spacing between the artwork and the text.
    static let songRowArtworkSide: CGFloat = 48
    static let songRowSpacing: CGFloat = 12
    static let songRowSeparatorInset = Sp.gutter + songRowArtworkSide + songRowSpacing
}

/// Motion curves, so transitions feel like one app instead of several.
enum Motion {
    static let cell = Animation.snappy(duration: 0.22)
    static let panel = Animation.easeInOut(duration: 0.28)
    static let lyricScroll = Animation.easeInOut(duration: 0.30)
    static let toast = Animation.easeOut(duration: 0.24)
    static let launch = Animation.easeInOut(duration: 0.32)
    static let sheet = Animation.spring(response: 0.42, dampingFraction: 0.88)
}
