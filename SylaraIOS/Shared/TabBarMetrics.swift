import SwiftUI
import UIKit

/// Live geometry of the system tab bar.
///
/// The mini player is meant to read as a sibling of the tab bar: same width,
/// same rounded-rectangle outline, just a little shorter. SwiftUI cannot report
/// the tab bar's frame, and the inset is not a constant — iOS 26 floats the bar
/// with a margin while older systems run it edge to edge, and iPad centres it.
/// So the numbers are read from the real `UITabBar` at runtime instead of being
/// guessed in a literal.
struct TabBarMetrics: Equatable {
    /// Distance from the window's edge to the bar, in points.
    var inset: CGFloat
    /// Height of the bar itself, in points.
    var height: CGFloat
}

/// Invisible probe. Put it anywhere inside the tab hierarchy; it walks up to the
/// window and reports the tab bar it finds there. It also dresses that bar with
/// the same material the mini player uses, which SwiftUI's
/// `.toolbarBackground` cannot express.
struct TabBarMetricsProbe: UIViewRepresentable {
    /// `true` when the mini player is on the frosted finish (ultraThin material):
    /// the bar then gets the same blur. `false` when the mini player is on
    /// Liquid Glass (iOS 26): the bar keeps the system's own default background,
    /// which on iOS 26 is already liquid glass — forcing a blur would downgrade
    /// it below the mini player.
    var frosted: Bool = true
    var onChange: (TabBarMetrics?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.frosted = frosted
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onChange = onChange
        if uiView.frosted != frosted {
            uiView.frosted = frosted
            uiView.invalidateAppearance()
        }
        uiView.reportSoon()
    }

    final class ProbeView: UIView {
        var onChange: ((TabBarMetrics?) -> Void)?
        var frosted = true
        private var lastReport: TabBarMetrics?
        private var isScheduled = false
        private weak var dressedBar: UITabBar?
        private var dressedFrosted: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportSoon()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportSoon()
        }

        func invalidateAppearance() {
            dressedBar = nil
        }

        /// The bar is laid out after this view, so the read is deferred by one
        /// run loop pass — otherwise the first report is a zero-sized bar.
        func reportSoon() {
            guard !isScheduled else { return }
            isScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isScheduled = false
                self.report()
            }
        }

        private func report() {
            guard let window, let bar = Self.findTabBar(in: window) else { return }
            dress(bar)

            let frame = bar.convert(bar.bounds, to: nil)
            guard frame.width > 0, frame.height > 0 else { return }

            // Symmetric reading, so a safe-area shift never pushes the bar off
            // centre against the tab bar.
            let leading = frame.minX
            let trailing = window.bounds.width - frame.maxX
            let metrics = TabBarMetrics(
                inset: max(0, max(leading, trailing)),
                height: frame.height
            )
            guard metrics != lastReport else { return }
            lastReport = metrics
            onChange?(metrics)
        }

        /// Frosted glass, matching `GlassPanel`.
        ///
        /// `.systemUltraThinMaterial` is the UIKit twin of SwiftUI's
        /// `.ultraThinMaterial` — the very material the mini player draws — so
        /// the two bars read as one family instead of a flat strip under a
        /// frosted capsule.
        private func dress(_ bar: UITabBar) {
            // Applied once per bar and per style. Assigning an appearance
            // triggers a layout pass, so re-applying on every report would feed
            // itself.
            guard dressedBar !== bar || dressedFrosted != frosted else { return }

            dressedBar = bar
            dressedFrosted = frosted

            let appearance = UITabBarAppearance()
            if frosted {
                // The UIKit twin of SwiftUI's `.ultraThinMaterial` — the very
                // material the mini player draws, so the two bars read as one
                // family regardless of whether a wallpaper is on.
                appearance.configureWithDefaultBackground()
                appearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
                appearance.backgroundColor = .clear
                appearance.shadowColor = .clear
            } else {
                // Liquid Glass: the system draws its own floating glass here on
                // iOS 26; overriding it with a blur would mismatch the mini
                // player instead of matching it.
                appearance.configureWithDefaultBackground()
            }
            bar.standardAppearance = appearance
            bar.scrollEdgeAppearance = appearance
        }

        private static func findTabBar(in root: UIView) -> UITabBar? {
            if let bar = root as? UITabBar, bar.window != nil, bar.bounds.height > 0 {
                return bar
            }
            for subview in root.subviews {
                if let bar = findTabBar(in: subview) { return bar }
            }
            return nil
        }
    }
}
