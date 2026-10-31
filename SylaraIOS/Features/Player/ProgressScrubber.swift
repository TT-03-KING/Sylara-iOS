import SwiftUI
import UIKit

/// The progress bar, drawn and tracked by UIKit.
///
/// SwiftUI's `DragGesture` re-evaluates the whole `NowPlayingView` body on every
/// touch event, and the bar's width was a layout value computed in that body.
/// At high move rates the bar lagged the finger because each event rebuilt
/// the SwiftUI tree before the next frame could be drawn. This view keeps the finger position in a `CADisplayLink`
/// sampled UIView and paints the track in `draw(_:)`, so the fill follows the
/// touch independently of SwiftUI. Playback state is still notified to the
/// player, but at a lower rate than the drawing, because those updates are only
/// needed for the time readout and the lyric highlight.
struct ProgressScrubber: UIViewRepresentable {
    /// The playback position to show when no drag is in progress, 0...1.
    var progress: Double
    var trackColor: Color
    var fillColor: Color
    var onScrubBegan: () -> Void
    var onPreview: (Double) -> Void
    var onCommit: (Double) -> Void
    var onCancel: () -> Void

    func makeUIView(context: Context) -> ProgressScrubberView {
        let view = ProgressScrubberView()
        configure(view)
        return view
    }

    func updateUIView(_ uiView: ProgressScrubberView, context: Context) {
        configure(uiView)
        uiView.setProgress(progress)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ProgressScrubberView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: 24)
    }

    private func configure(_ view: ProgressScrubberView) {
        view.trackColor = UIColor(trackColor)
        view.fillColor = UIColor(fillColor)
        view.onScrubBegan = onScrubBegan
        view.onPreview = onPreview
        view.onCommit = onCommit
        view.onCancel = onCancel
    }
}

/// A capsule track with a filled leading portion.
///
/// The drag starts on touch-down, not after a delay: a long-press recogniser with
/// zero minimum duration behaves like a pan for movement but reports the first
/// touch immediately, which the pan recogniser does not do until it has decided
/// the touch is a drag. That first-sample delay is what made the bar jump to the
/// finger a few points late.
final class ProgressScrubberView: UIView {
    var trackColor: UIColor = .secondaryLabel {
        didSet { setNeedsDisplay() }
    }
    var fillColor: UIColor = .label {
        didSet { setNeedsDisplay() }
    }

    var onScrubBegan: (() -> Void)?
    var onPreview: ((Double) -> Void)?
    var onCommit: ((Double) -> Void)?
    var onCancel: (() -> Void)?

    private static let trackHeight: CGFloat = 12
    private static let previewInterval: CFTimeInterval = 1.0 / 30.0
    private static let minimumProgressDelta = 0.0001

    private var displayedProgress: Double = 0
    private var isDragging = false
    private var displayLink: CADisplayLink?
    private var lastPreviewTime: CFTimeInterval = 0
    private var lastPreviewedProgress: Double = -1

    private lazy var scrubGesture: UILongPressGestureRecognizer = {
        let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handleScrub(_:)))
        gesture.minimumPressDuration = 0
        // The gesture must not fail just because the finger left the original
        // touch point: the whole bar is the scrubbing surface, including its ends.
        gesture.allowableMovement = .greatestFiniteMagnitude
        gesture.cancelsTouchesInView = true
        gesture.delaysTouchesBegan = false
        return gesture
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = [.adjustable]
        accessibilityLabel = "播放进度"
        addGestureRecognizer(scrubGesture)
    }

    deinit {
        displayLink?.invalidate()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 24)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let barHeight = min(Self.trackHeight, bounds.height)
        let barRect = CGRect(
            x: bounds.minX,
            y: bounds.midY - barHeight / 2,
            width: bounds.width,
            height: barHeight
        )
        guard barRect.width > 0, barRect.height > 0 else { return }

        let trackPath = UIBezierPath(
            roundedRect: barRect,
            cornerRadius: barRect.height / 2
        )

        context.saveGState()
        trackColor.resolvedColor(with: traitCollection).setFill()
        trackPath.fill()

        // Clip the straight fill to the capsule so the leading corner stays
        // round at every width instead of being squared off by the fill rect.
        trackPath.addClip()
        let clamped = min(1, max(0, displayedProgress))
        let fillWidth = barRect.width * CGFloat(clamped)
        if fillWidth > 0 {
            fillColor.resolvedColor(with: traitCollection).setFill()
            context.fill(CGRect(
                x: barRect.minX,
                y: barRect.minY,
                width: fillWidth,
                height: barRect.height
            ))
        }
        context.restoreGState()
    }

    func setProgress(_ progress: Double) {
        // The finger owns the position for the whole gesture. Playback ticks
        // still arrive while dragging, and applying them would pull the fill
        // back towards the audio position between frames.
        guard !isDragging else { return }
        let clamped = min(1, max(0, progress))
        guard abs(clamped - displayedProgress) > Self.minimumProgressDelta else { return }
        displayedProgress = clamped
        updateAccessibilityValue()
        setNeedsDisplay()
    }

    @objc private func handleScrub(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            isDragging = true
            let ratio = ratio(at: gesture.location(in: self))
            displayedProgress = ratio
            updateAccessibilityValue()
            setNeedsDisplay()
            lastPreviewTime = 0
            lastPreviewedProgress = -1
            onScrubBegan?()
            notifyPreview(ratio, force: true)
            startDisplayLink()
        case .changed:
            // Touch events and the display link both feed the bar. Whichever
            // arrives first wins; the throttle below keeps the player from being
            // notified more often than its observers can use.
            apply(ratio(at: gesture.location(in: self)))
        case .ended:
            let ratio = ratio(at: gesture.location(in: self))
            finishDrag(at: ratio, cancelled: false)
        case .cancelled, .failed:
            finishDrag(at: displayedProgress, cancelled: true)
        default:
            break
        }
    }

    private func finishDrag(at ratio: Double, cancelled: Bool) {
        stopDisplayLink()
        isDragging = false
        displayedProgress = ratio
        updateAccessibilityValue()
        setNeedsDisplay()
        if cancelled {
            onCancel?()
        } else {
            onCommit?(ratio)
        }
    }

    private func apply(_ ratio: Double) {
        if abs(ratio - displayedProgress) > Self.minimumProgressDelta {
            displayedProgress = ratio
            updateAccessibilityValue()
            setNeedsDisplay()
        }
        notifyPreview(ratio, force: false)
    }

    /// Sends the finger position to the player no more than 30 times a second.
    /// The bar itself is painted every frame, so this only paces the time
    /// readout and the lyric highlight, which do not need 120 Hz.
    private func notifyPreview(_ ratio: Double, force: Bool) {
        let now = CACurrentMediaTime()
        if !force {
            guard abs(ratio - lastPreviewedProgress) > Self.minimumProgressDelta else { return }
            guard now - lastPreviewTime >= Self.previewInterval else { return }
        }
        lastPreviewTime = now
        lastPreviewedProgress = ratio
        onPreview?(ratio)
    }

    private func startDisplayLink() {
        stopDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(handleFrame))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 30,
            maximum: 120,
            preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleFrame() {
        guard isDragging else { return }
        apply(ratio(at: scrubGesture.location(in: self)))
    }

    private func ratio(at point: CGPoint) -> Double {
        guard bounds.width > 0 else { return 0 }
        return min(1, max(0, Double(point.x / bounds.width)))
    }

    private func updateAccessibilityValue() {
        accessibilityValue = "\(Int((displayedProgress * 100).rounded()))%"
    }

    override func accessibilityIncrement() {
        adjustProgress(by: 0.05)
    }

    override func accessibilityDecrement() {
        adjustProgress(by: -0.05)
    }

    private func adjustProgress(by delta: Double) {
        guard !isDragging else { return }
        let next = min(1, max(0, displayedProgress + delta))
        displayedProgress = next
        updateAccessibilityValue()
        setNeedsDisplay()
        onScrubBegan?()
        onPreview?(next)
        onCommit?(next)
    }
}
