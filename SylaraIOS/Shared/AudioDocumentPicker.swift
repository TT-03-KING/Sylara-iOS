import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Document picker for local audio files.
///
/// The abstract `UTType.audio` alone makes `UIDocumentPickerViewController`
/// present an unusable, empty list on some iOS versions, which is why the
/// favorite screen's import button looked dead. Concrete audio types are
/// therefore listed explicitly.
struct AudioDocumentPicker: UIViewControllerRepresentable {
    let onSelect: ([URL]) -> Void
    let onCancel: () -> Void

    static var contentTypes: [UTType] {
        var types: [UTType] = [.mp3, .wav, .aiff, .mpeg4Audio, .audio]
        let extensions = [
            "flac", "m4a", "aac", "aif", "aifc", "caf", "ogg", "oga", "opus",
            "wv", "ape", "m4b", "amr", "ac3", "dts", "dsf", "tta", "mka",
            "mp2", "mpga", "weba", "3gp", "3g2", "asf", "au", "snd", "mid", "midi"
        ]
        for fileExtension in extensions {
            if let type = UTType(filenameExtension: fileExtension) {
                types.append(type)
            }
        }
        return types
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onSelect: onSelect, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: Self.contentTypes,
            asCopy: false
        )
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onSelect: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onSelect: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onSelect = onSelect
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            onSelect(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
