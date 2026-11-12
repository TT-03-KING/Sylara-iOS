import PhotosUI
import SwiftUI
import UIKit

/// Picks the page background and tunes how far it is pushed back behind text.
struct PageBackgroundSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme

    @State private var pickerItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var errorMessage: String?

    var body: some View {
        @Bindable var settings = settings

        return Form {
            Group {
                Section {
                    Picker("背景", selection: $settings.pageBackgroundStyle) {
                        ForEach(PageBackgroundStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.inline)
                    .pageRow()
                } header: {
                    Text("类型")
                } footer: {
                    Text(footerText)
                }

                if settings.pageBackgroundStyle == .image {
                    Section("图片") {
                        PhotosPicker(selection: $pickerItem, matching: .images) {
                            Label(
                                settings.pageBackgroundImageName == nil ? "选择图片" : "更换图片",
                                systemImage: "photo.on.rectangle"
                            )
                        }
                        .pageRow()

                        if settings.pageBackgroundImageName != nil {
                            Button(role: .destructive) {
                                BackgroundImageStore.delete(name: settings.pageBackgroundImageName)
                                settings.pageBackgroundImageName = nil
                                // Nothing left to show, so the style goes back to
                                // the plain background instead of an empty photo.
                                settings.pageBackgroundStyle = .system
                            } label: {
                                Label("移除图片", systemImage: "trash")
                            }
                            .pageRow()
                        }
                    }
                }

                if settings.pageBackgroundStyle != .system {
                    Section {
                        sliderRow(
                            "模糊",
                            value: $settings.pageBackgroundBlur,
                            range: 0...30,
                            format: "%.0f"
                        )
                        // Two separate values, one per mode. Darkening a picture
                        // behind dark text only makes it harder to read, so light
                        // mode lightens it instead — and each mode keeps its own
                        // slider rather than sharing one that means the opposite
                        // thing half the time.
                        if colorScheme == .dark {
                            sliderRow(
                                "压暗",
                                value: $settings.pageBackgroundDim,
                                range: 0...0.7,
                                format: "%.2f"
                            )
                        } else {
                            sliderRow(
                                "提亮",
                                value: $settings.pageBackgroundLift,
                                range: 0...0.7,
                                format: "%.2f"
                            )
                        }
                    } header: {
                        Text("外观")
                    } footer: {
                        Text(
                            colorScheme == .dark
                                ? "深色模式下把背景压暗，浅色文字更清楚。"
                                    + "切到浅色模式会改用「提亮」，两个值分别保存。"
                                : "浅色模式下把背景提亮，深色文字更清楚。"
                                    + "切到深色模式会改用「压暗」，两个值分别保存。"
                        )
                    }
                }
            }
            .pageRow()
        }
        .pageSurface()
        .navigationTitle("页面背景")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task { @MainActor in
                await importImage(item)
            }
        }
        .overlay {
            if isImporting {
                ProgressView()
                    .padding(Sp.l)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.card))
            }
        }
        .alert(
            "无法设置背景",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )
        ) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var footerText: String {
        switch settings.pageBackgroundStyle {
        case .system:
            return "和没有设置过时一样，使用系统背景。"
        case .image:
            return "从相册选一张图，压缩后保存在本机，不会上传。"
        case .artwork:
            return "播放时用当前封面作为背景，切歌时自动过渡。"
        }
    }

    private func sliderRow(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        format: String
    ) -> some View {
        VStack(alignment: .leading, spacing: Sp.xs) {
            HStack {
                Text(title)
                Spacer(minLength: Sp.s)
                Text(String(format: format, value.wrappedValue))
                    .font(Ty.numeric)
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
        .padding(.vertical, Sp.xxs)
        .pageRow()
    }

    private func importImage(_ item: PhotosPickerItem) async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }

        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                errorMessage = "无法读取这张图片，换一张试试。"
                return
            }
            let previousName = settings.pageBackgroundImageName
            let name = try BackgroundImageStore.save(image)
            settings.pageBackgroundImageName = name
            settings.pageBackgroundStyle = .image
            // Deleted after the new one is stored, so a failed save cannot leave
            // the user with no background at all.
            BackgroundImageStore.delete(name: previousName)
            pickerItem = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
