import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private struct LyricsImportModifier: ViewModifier {
    @Environment(LibraryStore.self) private var library
    @Environment(LyricsService.self) private var lyricsService
    @Environment(AudioPlayerService.self) private var player

    @Binding var target: Song?
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            LyricsDocumentPicker { url in
                isPresented = false
                importLyrics(from: url)
            }
            .ignoresSafeArea()
        }
    }

    private func importLyrics(from url: URL) {
        guard let target else { return }
        // Reading and decoding an LRC can take a moment, and this callback runs
        // on the main actor, so the file work moves off it first.
        Task {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: url, options: .mappedIfSafe)
                }.value
                guard let decoded = TextDecoding.decode(data) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                // Imported lyrics always replace whatever the audio file carries.
                try lyricsService.attachExternalLyrics(decoded, to: target)
                // Only needed to persist the change; the sort timestamp is not
                // touched, and the lyrics cache was already invalidated above.
                library.touch(target)
                if player.currentSong?.id == target.id {
                    player.refreshCurrentSong()
                }
                library.noticeMessage = "歌词已绑定到《\(target.title)》，将优先于文件内嵌歌词"
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "导入歌词失败",
                    message: error.localizedDescription
                )
            }
            _target.wrappedValue = nil
        }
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

private struct LyricsDocumentPicker: UIViewControllerRepresentable {
    let onSelect: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        var types: [UTType] = [.plainText, .text]
        if let lrc = UTType(filenameExtension: "lrc") {
            types.insert(lrc, at: 0)
        }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types,
            asCopy: false
        )
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onSelect: (URL) -> Void

        init(onSelect: @escaping (URL) -> Void) {
            self.onSelect = onSelect
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard let url = urls.first else { return }
            onSelect(url)
        }
    }
}
