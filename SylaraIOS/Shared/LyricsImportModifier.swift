import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// The document picker for attaching an LRC file to one song, plus the import
/// that follows the pick.
///
/// Presented as a case of the host view's single `.sheet(item:)` enum rather
/// than through its own sheet modifier: stacking several `.sheet` modifiers on
/// one view is undefined behaviour — on some iOS builds only the last one ever
/// presents, which reads to the user as "this button does nothing" (the same
/// trap as two `.fileImporter`s).
struct LyricsImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @Environment(LyricsService.self) private var lyricsService
    @Environment(AudioPlayerService.self) private var player

    let song: Song

    var body: some View {
        LyricsDocumentPicker { url in
            // The system picker's own UI is gone once a file is chosen; the
            // wrapping sheet has to go too, or an empty one is left behind.
            dismiss()
            importLyrics(from: url)
        }
        .ignoresSafeArea()
    }

    private func importLyrics(from url: URL) {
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
                try lyricsService.attachExternalLyrics(decoded, to: song)
                // Only needed to persist the change; the sort timestamp is not
                // touched, and the lyrics cache was already invalidated above.
                library.touch(song)
                if player.currentSong?.id == song.id {
                    player.refreshCurrentSong()
                }
                library.notify("歌词已绑定到《\(song.title)》，将优先于文件内嵌歌词")
            } catch {
                library.errorPresentation = AppErrorPresentation(
                    title: "导入歌词失败",
                    message: error.localizedDescription
                )
            }
        }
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
