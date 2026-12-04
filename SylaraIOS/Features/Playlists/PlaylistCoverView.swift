import SwiftUI
import UIKit

/// 歌单封面的统一出口：相册照片优先，其次手选歌曲封面，最后自动封面。
///
/// 之前封面只可能是歌单里某首歌的 ArtworkView；相册照片加入后，三个显示点
/// （歌单网格、列表行、加入歌单的 picker）都要做同一层判断，收拢到这里。
///
/// 照片解码带一层静态缓存：`customCoverData` 是 externalStorage，每次 body
/// 都从磁盘读原始字节再解码的话，网格一滑动就是几十次磁盘 IO。
struct PlaylistCoverView: View {
    let playlist: Playlist
    var cornerRadius: CGFloat = Rd.card

    var body: some View {
        if let image = Self.image(for: playlist) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            ArtworkView(song: playlist.coverSong, cornerRadius: cornerRadius)
        }
    }

    private static let cache = NSCache<NSString, UIImage>()

    private static func image(for playlist: Playlist) -> UIImage? {
        guard let data = playlist.customCoverData else { return nil }
        let key = playlist.id.uuidString as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = UIImage(data: data) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
