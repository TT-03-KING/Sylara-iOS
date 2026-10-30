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
            Section("主歌词") {
                slider(
                    title: "字号",
                    value: $settings.lyricsFontSize,
                    range: 18...48,
                    label: "\(Int(settings.lyricsFontSize))"
                )
                weightPicker(
                    title: "字重",
                    selection: $settings.lyricsFontWeight,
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
            }
        }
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

/// Cover density, corner radius and the player's text styling.
///
/// Colour used to live under 资料库 next to the sort pickers, which is not where
/// anyone would look for it.
struct CoverStyleView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        return Form {
            Section("资料库封面") {
                SettingsRow(title: "封面密度") {
                    Picker("封面密度", selection: $settings.gridDensity) {
                        ForEach(GridDensity.allCases) { density in
                            Text(density.title).tag(density)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text("封面圆角")
                        Spacer()
                        Text("\(Int(settings.artworkCornerRadius))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settings.artworkCornerRadius, in: 0...28, step: 1)
                        .accessibilityLabel("封面圆角")
                        .accessibilityValue("\(Int(settings.artworkCornerRadius))")
                }
            }

            Section {
                ColorPicker(
                    "文字颜色",
                    selection: Binding(
                        get: { settings.playerTextColor },
                        set: { settings.setPlayerTextColor($0) }
                    ),
                    supportsOpacity: false
                )
                VStack(alignment: .leading) {
                    HStack {
                        Text("文字粗细")
                        Spacer()
                        Text("\(settings.playerTextWeight)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(settings.playerTextWeight) },
                            set: { settings.playerTextWeight = Int($0) }
                        ),
                        in: 300...900,
                        step: 100
                    )
                    .accessibilityLabel("文字粗细")
                    .accessibilityValue("\(settings.playerTextWeight)")
                }
            } header: {
                Text("播放界面")
            } footer: {
                Text("同时作用于歌词、歌曲信息和播放队列面板。")
            }
        }
        .navigationTitle("封面与色彩")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The launch animation, which is decorative and on its own screen.
struct LaunchSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        return Form {
            Section {
                VStack(alignment: .leading) {
                    HStack {
                        Text("时长")
                        Spacer()
                        Text(String(format: "%.1f 秒", settings.launchAnimationDuration))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $settings.launchAnimationDuration,
                        in: 0.5...4,
                        step: 0.1
                    )
                    .accessibilityLabel("开屏动画时长")
                    .accessibilityValue(String(format: "%.1f 秒", settings.launchAnimationDuration))
                }
                SettingsRow(title: "显示进度条") {
                    Toggle("显示进度条", isOn: $settings.showLaunchProgress)
                        .labelsHidden()
                }
            } header: {
                Text("开屏动画")
            } footer: {
                Text("只影响应用启动时的过场，不影响播放。")
            }
        }
        .navigationTitle("启动")
        .navigationBarTitleDisplayMode(.inline)
    }
}
