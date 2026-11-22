import SwiftUI

/// 一个多选动作。标题即身份：同一根操作条里不会出现两个同名动作。
struct SelectionAction: Identifiable {
    let title: String
    let icon: String
    let handler: () -> Void

    var id: String { title }
}

/// 多选操作条。在线列表和本地列表共用这一根。
///
/// 尺寸是照着迷你播放条抄的：同一条 `miniPlayerHeight` 高的胶囊、同样的圆角
/// （高度的一半）、同一层毛玻璃、同样的阴影和留边。它从播放条上方浮出来时，
/// 读起来像是播放条往上长了一格，而不是另一套控件贴在屏幕上。
///
/// 里面只有三样东西：左边的计数、中间等宽排开的动作、右边的退出。动作默认
/// 图标在上、文案在下——和播放条那两个纯图标按钮的尺度一致，但多了文字，
/// 免得用户对着三个符号猜。
struct SelectionActionBar: View {
    let count: Int
    var isWorking = false
    let actions: [SelectionAction]
    let onCancel: () -> Void

    private var barHeight: CGFloat { LayoutMetrics.miniPlayerHeight }
    private var cornerRadius: CGFloat { barHeight / 2 }
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
    private var enabled: Bool { count > 0 && !isWorking }

    var body: some View {
        HStack(spacing: 0) {
            countLabel
            ForEach(actions) { item in
                actionButton(item)
            }
            cancelButton
        }
        .padding(.leading, Sp.m)
        .padding(.trailing, Sp.xs)
        .frame(height: barHeight)
        .clipShape(shape)
        .glassPanel(cornerRadius: cornerRadius)
        .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
        .overlay {
            if isWorking {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.ultraThinMaterial, in: shape)
            }
        }
        // 和播放条同一套留边：左右各让一格，底下让出播放条占的高度。
        .padding(.horizontal, Sp.m)
        .padding(.bottom, LayoutMetrics.miniPlayerTotalHeight + Sp.s)
    }

    // MARK: - 三块

    /// 计数占一格，宽高和动作块对齐，读起来是同一行的第一格。
    private var countLabel: some View {
        VStack(spacing: 0) {
            Text("\(count)")
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Text("已选")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(width: 34)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已选 \(count) 首")
    }

    /// 三个动作等宽：`maxWidth: .infinity` 让它们把中间的宽度均分，
    /// 不随文案长短跑偏。
    private func actionButton(_ item: SelectionAction) -> some View {
        Button(action: item.handler) {
            VStack(spacing: 1) {
                Image(systemName: item.icon)
                    .font(.system(size: 15, weight: .medium))
                Text(item.title)
                    .font(Ty.caption2.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.primary : Color.secondary)
        .disabled(!enabled)
        .accessibilityLabel(item.title)
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 30, height: barHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(isWorking)
        .accessibilityLabel("退出多选")
    }
}
