#if os(iOS)
import SwiftUI

struct NowayOnboardingDownload: View {
    let cache: NowayOnboardingSceneCache

    var body: some View {
        Group {
            switch cache.state {
            case .idle, .downloading:
                ProgressView(NowayLocalized("Downloading your 360° scene…"))
            case .ready:
                EmptyView()
            case .failed:
                VStack(spacing: 8) {
                    Text(NowayLocalized("The scene could not be downloaded. Check your connection and try again."))
                    Button(NowayLocalized("Try again")) { Task { await cache.retry() } }
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("noway.onboarding.retry")
                }
            }
        }
        .font(.footnote)
    }
}

enum GuideTarget: Hashable {
    case camera, shutter, save, draft, send, processing, result
}

enum GuideCutout {
    case circle, capsule, rounded(CGFloat)

    func path(in frame: CGRect) -> Path {
        switch self {
        case .circle:
            let side = max(frame.width, frame.height)
            return Circle().path(in: CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side))
        case .capsule: return Capsule().path(in: frame)
        case .rounded(let radius): return RoundedRectangle(cornerRadius: radius).path(in: frame)
        }
    }
}

private struct GuideElement {
    let anchor: Anchor<CGRect>
    let shape: GuideCutout
}

private struct GuideBounds: PreferenceKey {
    static var defaultValue: [GuideTarget: GuideElement] { [:] }
    static func reduce(value: inout [GuideTarget: GuideElement], nextValue: () -> [GuideTarget: GuideElement]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

extension View {
    func guideTarget(_ target: GuideTarget?, shape: GuideCutout = .circle) -> some View {
        anchorPreference(key: GuideBounds.self, value: .bounds) { anchor in
            target.map { [$0: GuideElement(anchor: anchor, shape: shape)] } ?? [:]
        }
    }

    func guidedStep(_ step: NowayOnboardingStore.Step?, target: GuideTarget?, hint: String) -> some View {
        overlayPreferenceValue(GuideBounds.self) { bounds in
            if let step {
                GuideOverlay(step: step, element: target.flatMap { bounds[$0] }, underline: target == .processing, hint: hint)
                    .id(target)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct GuideOverlay: View {
    let step: NowayOnboardingStore.Step
    let element: GuideElement?
    let underline: Bool
    let hint: String

    var body: some View {
        GeometryReader { proxy in
            let frame = element.map { proxy[$0.anchor] }
            let visible = frame.map { CGRect(origin: .zero, size: proxy.size).contains(CGPoint(x: $0.midX, y: $0.midY)) } == true
            if let frame, visible {
                let opening = frame.insetBy(dx: -6, dy: -6)
                ZStack(alignment: .topLeading) {
                    Color.black.opacity(step == .camera ? 0.42 : 0.60).ignoresSafeArea()
                    (element?.shape ?? .circle).path(in: opening)
                        .fill(.black)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
                if underline {
                    GuideUnderlines(frame: opening)
                        .accessibilityHidden(true)
                }
                GuideArrow(target: opening, size: proxy.size, hint: hint)
            } else if !hint.isEmpty && step != .camera {
                GuideHint(hint: hint)
                    .padding(.top, 76)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

private struct GuideUnderlines: View {
    let frame: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn: CGFloat = 0

    var body: some View {
        let path = Path { pen in
            let y = frame.maxY + 4
            pen.move(to: CGPoint(x: frame.minX + 3, y: y))
            pen.addQuadCurve(to: CGPoint(x: frame.midX - 5, y: y + 1),
                             control: CGPoint(x: frame.minX + frame.width * 0.25, y: y + 3))
            pen.move(to: CGPoint(x: frame.midX + 5, y: y + 1))
            pen.addQuadCurve(to: CGPoint(x: frame.maxX - 3, y: y),
                             control: CGPoint(x: frame.maxX - frame.width * 0.25, y: y + 3))
        }
        ZStack {
            path.trim(from: 0, to: reduceMotion ? 1 : drawn)
                .stroke(.black, style: StrokeStyle(lineWidth: 5, lineCap: .round))
            path.trim(from: 0, to: reduceMotion ? 1 : drawn)
                .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.45)) { drawn = 1 }
        }
    }
}

private struct GuideHint: View {
    let hint: String

    var body: some View {
        Text(NowayLocalized(hint))
            .font(.headline.weight(.semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .shadow(color: .black, radius: 2, y: 1)
            .accessibilityIdentifier("noway.onboarding.guide")
    }
}

/// A continuous pen stroke, mirrored toward the interior at screen edges.
private struct GuideArrow: View {
    let target: CGRect
    let size: CGSize
    let hint: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn: CGFloat = 0

    var body: some View {
        let above = target.minY >= 220 || target.minY > size.height - target.maxY
        let tip = CGPoint(x: target.midX, y: above ? target.minY - 6 : target.maxY + 6)
        let room = (above ? tip.y : size.height - tip.y) - 100
        let scale = min(1.12, max(0.38, room / 148))
        let dx = target.midX > size.width / 2 ? -scale : scale
        let dy = above ? scale : -scale
        let path = Path { pen in
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: tip.x + dx * x, y: tip.y + dy * y)
            }
            pen.move(to: point(19, -140))
            pen.addCurve(to: point(14, -62), control1: point(34, -111), control2: point(30, -80))
            pen.addCurve(to: point(-8, -77), control1: point(-1, -44), control2: point(-16, -60))
            pen.addCurve(to: point(13, -71), control1: point(-2, -94), control2: point(8, -89))
            pen.addCurve(to: tip, control1: point(22, -46), control2: point(10, -18))
            pen.move(to: point(-3, -17))
            pen.addQuadCurve(to: tip, control: point(0, -10))
            pen.addQuadCurve(to: point(14, -11), control: point(5, -6))
        }
        let stroke = path.trim(from: 0, to: reduceMotion ? 1 : drawn)
        let width = min(260, max(0, size.width - 32))
        let x = min(size.width - 16 - width / 2, max(16 + width / 2, tip.x + 19 * dx))
        let tail = tip.y - 140 * dy
        ZStack(alignment: .topLeading) {
            GuideHint(hint: hint)
                .frame(width: width, height: 0, alignment: above ? .bottom : .top)
                .offset(x: x - width / 2, y: tail + (above ? -10 : 10))
            stroke.stroke(.black.opacity(0.85), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            stroke.stroke(.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
        }
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.68)) {
                drawn = 1
            }
        }
    }
}
#endif
