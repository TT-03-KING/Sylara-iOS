import SwiftUI
import UIKit

/// A remote avatar that renders from an in-memory cache.
///
/// `AsyncImage` refetches on every appearance, so a list or a settings header
/// that is rebuilt showed its placeholder for a frame each time — the avatar
/// visibly flashed. A process-wide cache means the second render is
/// synchronous and identical to the first.
struct RemoteAvatar: View {
    let urlString: String?
    var side: CGFloat = 44
    /// `nil` clips to a circle (avatars); a number clips to a rounded square
    /// (playlist covers).
    var cornerRadius: CGFloat? = nil

    @State private var image: UIImage?

    var body: some View {
        base
            .frame(width: side, height: side)
            .clipShape(AvatarClipShape(cornerRadius: cornerRadius, side: side))
            .task(id: urlString) {
                guard image == nil,
                      let url = urlString.flatMap({ URL(string: $0)?.upgradedToHTTPS }) else { return }
                if let hit = RemoteAvatarCache.shared.cached(for: urlString) {
                    image = hit
                    return
                }
                guard let fetched = await RemoteAvatarCache.shared.load(url: url) else { return }
                withAnimation(nil) { image = fetched }
            }
    }

    @ViewBuilder
    private var base: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
        } else if let cached = RemoteAvatarCache.shared.cached(for: urlString) {
            Image(uiImage: cached)
                .resizable()
                .scaledToFill()
        } else {
            Rectangle().fill(Color.secondary.opacity(0.18))
        }
    }
}

/// `nil` radius means a circle; otherwise a rounded rectangle. A single Shape
/// type keeps `clipShape` valid (a Group of two Shapes is not itself a Shape).
private struct AvatarClipShape: Shape {
    let cornerRadius: CGFloat?
    let side: CGFloat

    func path(in rect: CGRect) -> Path {
        let radius = cornerRadius ?? min(rect.width, rect.height) / 2
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}

/// Process-wide avatar cache. Avatars are tiny and few, so a plain in-memory
/// dictionary with a hard cap is enough — no disk layer.
///
/// Not actor-isolated on purpose: the view reads it synchronously while
/// building, and a MainActor-isolated singleton would make that read an
/// isolation hop. A small lock covers the two-thread case (view body + fetch).
final class RemoteAvatarCache: @unchecked Sendable {
    static let shared = RemoteAvatarCache()

    private let lock = NSLock()
    private var memory: [String: UIImage] = [:]
    private var order: [String] = []
    private let limit = 120

    func cached(for key: String?) -> UIImage? {
        guard let key else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return memory[key]
    }

    func load(url: URL) async -> UIImage? {
        let key = url.absoluteString
        if let hit = cached(for: key) { return hit }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let image = UIImage(data: data) else { return nil }
            // Downsample once: an avatar is drawn at ≤64pt, and keeping the
            // original 500px rendition in memory for 120 accounts adds up.
            let scaled = await Task.detached(priority: .utility) {
                RemoteAvatarCache.downsample(image, to: 128)
            }.value
            lock.lock()
            memory[key] = scaled
            order.append(key)
            if order.count > limit {
                let evicted = order.removeFirst()
                memory[evicted] = nil
            }
            lock.unlock()
            return scaled
        } catch {
            return nil
        }
    }

    private static func downsample(_ image: UIImage, to side: CGFloat) -> UIImage {
        let size = CGSize(width: side, height: side)
        let ratio = max(size.width / image.size.width, size.height / image.size.height)
        let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        return UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(
                x: (size.width - drawSize.width) / 2,
                y: (size.height - drawSize.height) / 2,
                width: drawSize.width,
                height: drawSize.height
            ))
        }
    }
}
