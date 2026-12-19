import SwiftUI

struct PlaybackTimeline: View {
    @ObservedObject var coordinator: PlaybackCoordinator
    @ObservedObject var chrome: PlaybackChromePresentation
    let localization: AppLocalization

    private var scrubPosition: TimeInterval? {
        chrome.previewPosition(for: coordinator.displayedEntryID)
    }

    private var previewPosition: TimeInterval {
        scrubPosition ?? coordinator.position
    }

    private func editingChanged(_ editing: Bool) {
        if editing {
            if let id = coordinator.displayedEntryID { chrome.beginScrubbing(entryID: id) }
        } else {
            submit(chrome.endScrubbing(entryID: coordinator.displayedEntryID))
        }
    }

    private func submit(_ target: TimeInterval?) {
        guard let target, let id = coordinator.displayedEntryID else { return }
        Task {
            guard id == coordinator.displayedEntryID else { return }
            await coordinator.seek(to: target)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(localization.mediaDuration(previewPosition))
                .frame(minWidth: 36, alignment: .trailing)
            Slider(
                value: Binding(
                    get: { min(previewPosition, max(coordinator.duration, 0)) },
                    set: { submit(chrome.adjustTimeline(to: $0)) }
                ),
                in: TimelinePreview.sliderRange(duration: coordinator.duration),
                onEditingChanged: editingChanged
            )
            .controlSize(.small)
            .disabled(coordinator.duration <= 0)
            .modifier(TimelinePreview(
                duration: coordinator.duration, scrubPosition: scrubPosition, localization: localization
            ))
            .accessibilityLabel(localization.text("播放位置"))
            .accessibilityValue(positionDescription)
            .accessibilityHint(localization.text("调高或调低以定位播放位置"))
            Text(coordinator.duration > 0 ? localization.mediaDuration(coordinator.duration) : "–:––")
                .frame(minWidth: 36, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private var positionDescription: String {
        let position = localization.spokenDuration(previewPosition)
        guard coordinator.duration > 0 else {
            return localization.format("ui.unknownDuration", position)
        }
        return localization.format(
            "accessibility.positionAndDuration",
            position,
            localization.spokenDuration(coordinator.duration)
        )
    }
}

/// 保留系统滑块原有的键盘、旁白与点击行为。时间提示不参与命中测试或布局。
struct TimelinePreview: ViewModifier {
    let duration: TimeInterval
    let scrubPosition: TimeInterval?
    let localization: AppLocalization
    @State private var pointerX: CGFloat?

    // 小号系统滑块的滑钮中心在轨道两端各内缩约 7 点。
    private static let inset: CGFloat = 7

    static func sliderRange(duration: TimeInterval) -> ClosedRange<TimeInterval> {
        0...(duration.isFinite && duration > 0 ? duration : 1)
    }

    static func time(x: CGFloat, width: CGFloat, duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, duration > 0, width > 2 * inset else { return nil }
        let fraction = (x - inset) / (width - 2 * inset)
        return duration * min(1, max(0, fraction))
    }

    private func preview(width: CGFloat) -> (CGFloat, TimeInterval)? {
        if let scrubPosition, duration > 0 {
            let fraction = min(1, max(0, scrubPosition / duration))
            return (Self.inset + (width - 2 * Self.inset) * fraction, scrubPosition)
        }
        guard let x = pointerX, let time = Self.time(x: x, width: width, duration: duration) else { return nil }
        return (x, time)
    }

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                switch phase {
                case let .active(point): pointerX = point.x
                case .ended: pointerX = nil
                }
            }
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    if let (x, time) = preview(width: width) {
                        let labelWidth: CGFloat = duration >= 3_600 ? 82 : 60
                        let distance = labelWidth / 2 + 16
                        let center = x + labelWidth + 16 <= width ? x + distance : x - distance
                        Text(localization.mediaDuration(time))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: labelWidth, height: 22)
                            .background(Color.black.opacity(0.9), in: Capsule())
                            .overlay { Capsule().stroke(.white.opacity(0.35), lineWidth: 0.5) }
                            .position(x: center, y: proxy.size.height / 2)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}
