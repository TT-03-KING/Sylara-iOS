import Foundation
import SwiftUI
import UniformTypeIdentifiers

private struct LyricsImportModifier: ViewModifier {
    @Environment(LibraryStore.self) private var library
    @Environment(LyricsService.self) private var lyricsService
    @Environment(AudioPlayerService.self) private var player

    @Binding var target: Song?
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.fileImporter(
            isPresented: $isPresented,
            allowedContentTypes: lyricsTypes,
            allowsMultipleSelection: false
        ) { result in
            guard case let .success(urls) = result,
                  let url = urls.first,
                  let target else {
                return
            }

            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                var encoding: String.Encoding = .utf8
                let source = try String(contentsOf: url, usedEncoding: &encoding)
                try lyricsService.attachExternalLyrics(source, to: target)
                if player.currentSong?.id == target.id {
                    player.refreshCurrentSong()
                }
                library.noticeMessage = "歌词已绑定到《\(target.title)》"
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "导入歌词失败",
                    message: error.localizedDescription
                )
            }
            _target.wrappedValue = nil
        }
    }

    private var lyricsTypes: [UTType] {
        var types: [UTType] = [.plainText, .text]
        if let lrc = UTType(filenameExtension: "lrc") {
            types.insert(lrc, at: 0)
        }
        return types
    }
}

extension View {
    func lyricsImporter(
        target: Binding<Song?>,
        isPresented: Binding<Bool>
    ) -> some View {
        modifier(
            LyricsImportModifier(
                target: target,
                isPresented: isPresented
            )
        )
    }
}
