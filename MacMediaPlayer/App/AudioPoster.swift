import SwiftUI

struct AudioSummary: Equatable {
    let title: String
    let credits: String
    let fileInfo: String
}

/// 无内嵌封面时使用静态插画，播放进度只由下方的时间轴表达。
struct AudioPoster: View, Equatable {
    let summary: AudioSummary
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func == (lhs: AudioPoster, rhs: AudioPoster) -> Bool {
        lhs.summary == rhs.summary
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let horizontal = size.width >= 650 || (size.width >= 420 && size.height < 360)
            let layout = horizontal
                ? AnyLayout(HStackLayout(alignment: .center, spacing: min(42, size.width * 0.055)))
                : AnyLayout(VStackLayout(alignment: .center, spacing: 20))
            let side = horizontal
                ? min(size.width * 0.34, size.height * 0.72, 320)
                : min(size.width * 0.56, size.height * 0.5, 280)
            layout {
                CoverIllustration()
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: side * 0.065))
                    .shadow(color: .black.opacity(scheme == .dark ? 0.34 : 0.14), radius: side * 0.07, y: side * 0.04)
                    .accessibilityHidden(true)
                details(horizontal: horizontal, compact: size.width < 620 || size.height < 340)
            }
            .frame(maxWidth: min(850, size.width * 0.86))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if contrast != .increased {
                    LinearGradient(
                        colors: [.teal.opacity(0.16), .indigo.opacity(0.08), .clear],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                }
            }
        }
    }

    private func details(horizontal: Bool, compact: Bool) -> some View {
        VStack(alignment: horizontal ? .leading : .center, spacing: compact ? 7 : 11) {
            Text(summary.title)
                .font(.system(size: compact ? 21 : 30, weight: .semibold))
                .lineLimit(3)
                .truncationMode(.middle)
                .help(summary.title)
            if !summary.credits.isEmpty {
                Text(summary.credits)
                    .font(.system(size: compact ? 13 : 17))
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
            }
            if !summary.fileInfo.isEmpty {
                Text(summary.fileInfo)
                    .font(.system(size: compact ? 11 : 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, compact ? 3 : 6)
            }
        }
        .multilineTextAlignment(horizontal ? .leading : .center)
        .accessibilityElement(children: .combine)
    }
}

private struct CoverIllustration: View {
    var body: some View {
        Canvas { context, size in
            // 以 320 点为基准绘制日轮和两组等距曲线，适配不同大小的播放区域。
            context.scaleBy(x: size.width / 320, y: size.height / 320)
            let sky = Gradient(colors: [
                Color(red: 0.07, green: 0.12, blue: 0.28),
                Color(red: 0.13, green: 0.37, blue: 0.55),
                Color(red: 0.45, green: 0.76, blue: 0.76)
            ])
            context.fill(Path(CGRect(x: 0, y: 0, width: 320, height: 320)),
                         with: .linearGradient(sky, startPoint: .zero, endPoint: CGPoint(x: 170, y: 256)))
            let sun = Path(ellipseIn: CGRect(x: 148, y: 52, width: 108, height: 108))
            context.fill(sun, with: .linearGradient(
                Gradient(colors: [.init(red: 1, green: 0.96, blue: 0.78), .init(red: 1, green: 0.64, blue: 0.46)]),
                startPoint: CGPoint(x: 200, y: 50), endPoint: CGPoint(x: 200, y: 155)
            ))
            for index in 1...7 {
                let gap = CGFloat(index * 8)
                let ring = Path(ellipseIn: sun.boundingRect.insetBy(dx: -gap, dy: -gap))
                context.stroke(ring, with: .color(.white.opacity(0.16)), lineWidth: 0.6)
            }
            for layer in 0...1 {
                let base = CGFloat(130 + layer * 92)
                for index in 0...38 {
                    let y = base + CGFloat(index) * 5
                    let depth = CGFloat(index) * 1.3
                    var line = Path()
                    line.move(to: CGPoint(x: -8, y: y))
                    line.addCurve(
                        to: CGPoint(x: 328, y: y + (layer == 0 ? 60 : -60)),
                        control1: CGPoint(x: 110 + depth, y: y + (layer == 0 ? -90 : 95)),
                        control2: CGPoint(x: 165 + depth, y: y + (layer == 0 ? 126 : -90))
                    )
                    if index == 0 {
                        var hill = line
                        hill.addLine(to: CGPoint(x: 328, y: 328))
                        hill.addLine(to: CGPoint(x: -8, y: 328))
                        hill.closeSubpath()
                        let color = layer == 0 ? Color(red: 0.08, green: 0.39, blue: 0.49)
                            : Color(red: 0.04, green: 0.12, blue: 0.25)
                        context.fill(hill, with: .color(color))
                    }
                    let opacity = max(0.06, 0.72 - Double(index) * 0.025)
                    context.stroke(line, with: .color(Color.mint.opacity(opacity)), lineWidth: 0.9)
                }
            }
        }
    }
}
