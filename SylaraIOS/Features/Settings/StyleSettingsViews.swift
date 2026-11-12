import SwiftUI

/// Lyric typography, on its own screen.
///
/// These four sliders are the least frequently changed settings in the app, and
/// together they took most of a screen inside the main Settings list. One level
/// down they are easier to compare with each other and easy to ignore.
struct LyricsStyleView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        return Form {
            Group {
                Section("主歌词") {
                    slider(
                        title: "字号",
                        value: $settings.lyricsFontSize,
                        range: 18...48,
                        label: "\(Int(settings.lyricsFontSize))"
                    )
                    weightPicker(
                        title: "字重",
                        selection: settings.lyricsFontWeight,
                        apply: { settings.lyricsFontWeight = $0 }
                    )
                }

                Section {
                    slider(
                        title: "字号",
                        value: $settings.translationFontSize,
                        range: 12...30,
                        label: "\(Int(settings.translationFontSize))"
                    )
                    weightPicker(
                        title: "字重",
                        selection: settings.translationFontWeight,
                        apply: { settings.translationFontWeight = $0 }
                    )
                } header: {
                    Text("译文")
                } footer: {
                    Text("是否显示译文在设置首页切换。")
                }

                Section("预览") {
                    LyricStylePreview()
                        .pageRow()
                }
            }
            .pageRow()
        }
        .pageSurface()
        .navigationTitle("歌词样式")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func slider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        label: String
    ) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(label)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(label)
        }
        .pageRow()
    }

    private func weightPicker(
        title: String,
        selection: Int,
        apply: @escaping (Int) -> Void
    ) -> some View {
        SettingsRow(title: title) {
            Picker(title, selection: Binding(get: { selection }, set: apply)) {
                ForEach([300, 400, 500, 600, 700, 800, 900, 1000], id: \.self) { weight in
                    Text("\(weight)").tag(weight)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }
}

/// Shows the chosen lyric style with the current settings.
///
/// A slider with no sample is guesswork: the number meant nothing until the
/// player was opened and a song with lyrics happened to be playing.
private struct LyricStylePreview: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(spacing: 8) {
            Text("沿着风的方向慢慢走过去")
                .font(.system(
                    size: settings.lyricsFontSize,
                    weight: settings.fontWeight(settings.lyricsFontWeight)
                ))
                .multilineTextAlignment(.center)
            if settings.showTranslation {
                Text("walking slowly along the wind")
                    .font(.system(
                        size: settings.translationFontSize,
                        weight: settings.fontWeight(settings.translationFontWeight)
                    ))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Sp.m)
        .animation(Motion.cell, value: settings.lyricsFontSize)
        .animation(Motion.cell, value: settings.translationFontSize)
    }
}

/// Cover density and corner radius are no longer exposed: the defaults suit every
/// device, and the two sliders were the most fiddly controls in Settings for the
/// least benefit. `AppSettings` still stores them, so an older settings file
/// round-trips unchanged.
