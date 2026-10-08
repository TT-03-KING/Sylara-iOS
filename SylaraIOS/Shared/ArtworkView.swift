import SwiftUI
import UIKit

@MainActor
final class ArtworkImageCache {
    static let shared = ArtworkImageCache()
    private let images = NSCache<NSString, UIImage>()

    func image(for song: Song) -> UIImage? {
        let key = song.id.uuidString as NSString
        if let cached = images.object(forKey: key) {
            return cached
        }
        guard let data = song.artworkData, let image = UIImage(data: data) else {
            return nil
        }
        images.setObject(image, forKey: key)
        return image
    }

    func remove(songID: UUID) {
        images.removeObject(forKey: songID.uuidString as NSString)
    }
}

struct ArtworkView: View {
    let song: Song?
    var cornerRadius: CGFloat = 14
    var symbolScale: CGFloat = 0.28
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                placeholder
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: min(geometry.size.width, geometry.size.height) * symbolScale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: song?.id) {
            guard let song else {
                image = nil
                return
            }
            let loaded = ArtworkImageCache.shared.image(for: song)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                image = loaded
            }
        }
    }

    private var placeholder: some View {
        LinearGradient(
            colors: placeholderColors,
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var placeholderColors: [Color] {
        guard let song else {
            return [Color.gray.opacity(0.42), Color.gray.opacity(0.18)]
        }
        let seed = stableSeed(song.title + song.artist + song.album)
        let hue = Double(seed % 360) / 360
        return [
            Color(hue: hue, saturation: 0.48, brightness: 0.78),
            Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.34, brightness: 0.42)
        ]
    }

    private func stableSeed(_ value: String) -> Int {
        value.unicodeScalars.reduce(7) { partial, scalar in
            (partial * 31 + Int(scalar.value)) & 0x7FFF_FFFF
        }
    }
}
