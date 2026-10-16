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

    @Environment(\.colorScheme) private var colorScheme

    /// A white hairline reads as a highlight on a dark background but
    /// disappears entirely on a light one, so the stroke follows the scheme.
    private var strokeColor: Color {
        colorScheme == .dark ? .white.opacity(0.14) : .black.opacity(0.08)
    }

    func body(content: Content) -> some View {
        content
            .background(
                .ultraThinMaterial,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(strokeColor, lineWidth: 0.5)
            }
    }
}

extension View {
    func glassPanel(cornerRadius: CGFloat = Rd.panel) -> some View {
        modifier(GlassPanel(cornerRadius: cornerRadius))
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
