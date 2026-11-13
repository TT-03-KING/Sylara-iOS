import SwiftUI
import UIKit

struct EmptyStateView: View {
    let icon: String
    let title: String
    var message: String?
    var actionTitle: String?
    var action: (() -> Void)?
    /// A tighter variant for sheets and panels, where the full-size treatment
    /// would push the surrounding content off screen.
    var compact = false

    var body: some View {
        VStack(spacing: compact ? Sp.m : Sp.l) {
            Image(systemName: icon)
                .font(compact ? .title2.weight(.medium) : Ty.emptyStateIcon)
                .foregroundStyle(.secondary)
            Text(title)
                .font(compact ? Ty.sectionTitle : .title3.weight(.semibold))
                .multilineTextAlignment(.center)
            if let message {
                Text(message)
                    .font(compact ? Ty.caption : .subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, Sp.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Sp.xxxl)
        .padding(.vertical, compact ? Sp.xl : Sp.xxxl + Sp.xxl)
        // Full-page variants must fill the screen. A bare VStack collapses to
        // its own height, and the page-background layer behind the screen then
        // only paints that strip — the wallpaper squeezed into a band with the
        // bare surface showing above and below, on every empty/error state.
        // Sheet and panel variants stay hugging their content.
        .frame(maxHeight: compact ? nil : .infinity)
    }
}

/// Shared loading state, so panels do not each invent their own spinner.
struct LoadingStateView: View {
    var text: String?

    var body: some View {
        VStack(spacing: Sp.m) {
            ProgressView()
                .controlSize(.regular)
            if let text {
                Text(text)
                    .font(Ty.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Sp.xxl)
    }
}

/// A floating confirmation banner.
///
/// It is decoration, never a control: it must not intercept touches, or the
/// navigation bar and the top rows stay unresponsive for as long as it is on
/// screen, and it must not be read as content that pushes other views around.
struct ToastView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(Ty.toast)
            .foregroundStyle(.primary)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Sp.l + Sp.xxs)
            .padding(.vertical, Sp.m)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
            // Without this the capsule swallows taps on the toolbar underneath.
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isStaticText)
            // A single announcement, so VoiceOver reads the notice once instead
            // of treating it as ordinary on-screen text.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(message)
    }
}

struct GlassPanel: ViewModifier {
    var cornerRadius: CGFloat = Rd.panel
    /// Opacity of the tinted glass. `nil` keeps the panel's own default.
    var tintOpacity: Double? = nil
    /// Blur radius of the frosted layer in points, 0...20. 0 is clear glass.
    var frost: Double = 0

    @Environment(\.colorScheme) private var colorScheme

    /// A white hairline reads as a highlight on a dark background but
    /// disappears entirely on a light one, so the stroke follows the scheme.
    private var strokeColor: Color {
        colorScheme == .dark ? .white.opacity(0.18) : .black.opacity(0.08)
    }

    /// A translucent colour rather than a material. The page wallpaper is
    /// already blurred; putting a full material on top blurred it a second
    /// time and the mini player read as a grey fog. `frost` adds that layer
    /// back by degree, so the user can choose how frosted the glass is.
    private var panelFill: Color {
        let alpha = min(1, max(0, tintOpacity ?? (colorScheme == .dark ? 0.18 : 0.42)))
        return colorScheme == .dark
            ? Color.black.opacity(alpha)
            : Color.white.opacity(alpha)
    }

    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    // Only this layer is blurred, so the panel keeps a crisp
                    // edge while the frosted glass behind it goes from clear to
                    // hazy as the radius grows.
                    panelShape
                        .fill(.ultraThinMaterial)
                        .opacity(min(1, max(0, frost / 12)))
                        .blur(radius: CGFloat(min(20, max(0, frost))))
                    panelShape.fill(panelFill)
                }
                .clipShape(panelShape)
            }
            .overlay {
                panelShape.stroke(strokeColor, lineWidth: 0.5)
            }
    }
}

extension View {
    func glassPanel(
        cornerRadius: CGFloat = Rd.panel,
        tintOpacity: Double? = nil,
        frost: Double = 0
    ) -> some View {
        modifier(
            GlassPanel(
                cornerRadius: cornerRadius,
                tintOpacity: tintOpacity,
                frost: frost
            )
        )
    }

    /// Hides the keyboard when the user taps outside the search field or
    /// scrolls the list. The gesture is simultaneous so it never swallows taps
    /// meant for rows, buttons or artwork.
    func dismissesKeyboardOnInteraction() -> some View {
        simultaneousGesture(
            TapGesture().onEnded {
                Self.endSearchEditing()
            }
        )
        .scrollDismissesKeyboard(.immediately)
    }

    static func endSearchEditing() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    /// Expands a small visual control to a comfortable hit target without
    /// changing how large it looks.
    func minimumHitTarget() -> some View {
        frame(minWidth: Hit.minimum, minHeight: Hit.minimum)
            .contentShape(Rectangle())
    }
}

struct SelectionCheckmark: View {
    let isSelected: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
            // The unselected ring sits on top of arbitrary cover art, so it
            // needs an inner light ring and an outer dark one to stay visible on
            // both pale and dark artwork.
            Circle()
                .stroke(.black.opacity(0.35), lineWidth: 3)
            Circle()
                .stroke(.white.opacity(0.95), lineWidth: 1.6)
            if isSelected {
                Circle()
                    .fill(Color.accentColor)
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .black))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 28, height: 28)
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }
}

struct PageTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Ty.pageTitle)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A settings row built from plain strings.
///
/// `LabeledContent` with a custom label gives every row the same shape — title on
/// the left, value on the right — which the old settings screen did not: it mixed
/// verbatim toggles, sliders, menus and colour swatches, so no two rows lined up.
struct SettingsRow<Value: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var value: () -> Value

    var body: some View {
        LabeledContent {
            value()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(Ty.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        // No-op unless a page background is on, where it swaps the opaque
        // grouped card for a translucent one.
        .pageRow()
    }
}

extension SettingsRow where Value == Text {
    /// A row whose value is read-only text, e.g. the version number.
    init(title: String, detail: String? = nil, text: String) {
        self.init(title: title, detail: detail) {
            Text(text).foregroundStyle(.secondary)
        }
    }
}

/// The summary a settings entry shows before it is opened.
///
/// `NavigationLink` has no slot for a trailing value, so the current choice is
/// folded into the title's second line instead of being hidden one level down.
struct SettingsLinkRow: View {
    let title: String
    var summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(summary)
                .font(Ty.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
