import Foundation

/// 根据两首歌的分析结果生成衔接方案。纯函数，方便单独测试和调整。
enum AutoMixPlanner {
    static func plan(
        configuration: AutoMixConfiguration,
        outgoingDuration: TimeInterval,
        incomingAnalysis: AutoMixAnalysis?,
        outgoingAnalysis: AutoMixAnalysis?
    ) -> AutoMixPlan? {
        guard configuration.mode != .off else { return nil }
        let base = max(0, configuration.transitionDuration)
        guard outgoingDuration > 2 else { return nil }

        if configuration.mode == .fixed {
            let duration = min(base, max(0, outgoingDuration - 1))
            guard duration > 0 else { return nil }
            return AutoMixPlan(
                transitionDuration: duration,
                outgoingLeadTime: duration,
                incomingStartOffset: 0,
                fadeCurve: configuration.fadeCurve,
                incomingRate: 1,
                isSmart: false
            )
        }

        // 智能模式：让过渡时长尽量落在整小节上；分析不到 BPM 时用原值。
        var duration = max(0.5, base)
        if let bpm = outgoingAnalysis?.bpm ?? incomingAnalysis?.bpm, bpm > 40, bpm < 220 {
            let bar = 4 * 60 / bpm
            let bars = max(1, (duration / bar).rounded())
            duration = max(1, min(12, bars * bar))
        }
        let tailCut = max(0, configuration.tailCutSeconds)
        let lead = min(outgoingDuration - 1, duration + tailCut)
        guard lead > 0 else { return nil }

        var startOffset = 0.0
        if configuration.skipQuietOpening, let quiet = incomingAnalysis?.quietOpening {
            // 留 0.2 秒余量，且不让新曲直接从中间开始。
            startOffset = min(max(0, quiet - 0.2), 20)
        }

        var rate = 1.0
        if configuration.tempoMatching,
           let outgoingBPM = outgoingAnalysis?.bpm,
           let incomingBPM = incomingAnalysis?.bpm,
           outgoingBPM > 40, incomingBPM > 40 {
            let raw = outgoingBPM / incomingBPM
            let limit = max(0, configuration.maxTempoAdjustPercent) / 100
            rate = min(1 + limit, max(1 - limit, raw))
        }

        return AutoMixPlan(
            transitionDuration: max(0.5, min(duration, lead)),
            outgoingLeadTime: lead,
            incomingStartOffset: startOffset,
            fadeCurve: configuration.fadeCurve,
            incomingRate: rate,
            isSmart: true
        )
    }
}
