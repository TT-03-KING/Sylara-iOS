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
/// window and reports the tab bar it finds there.
struct TabBarMetricsProbe: UIViewRepresentable {
    var onChange: (TabBarMetrics?) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onChange = onChange
        uiView.reportSoon()
    }

    final class ProbeView: UIView {
        var onChange: ((TabBarMetrics?) -> Void)?
        private var lastReport: TabBarMetrics?
        private var isScheduled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportSoon()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportSoon()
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
