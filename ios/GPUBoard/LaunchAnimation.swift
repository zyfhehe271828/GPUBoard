import SwiftUI

private struct FanBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct ServerMark: View {
    let isLive: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image("GPUFan")
            .resizable()
            .brightness(scheme == .light ? -0.18 : 0)
            .frame(width: 32, height: 32)
            .anchorPreference(key: FanBounds.self, value: .bounds) { $0 }
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(isLive ? Color.teal : Color.secondary)
                    .frame(width: 8, height: 8)
                    .padding(2)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
                    .offset(x: 3, y: 3)
            }
            .accessibilityHidden(true)
    }
}

/// Keep the dashboard mounted so its first refresh can run during the animation.
struct LaunchAnimation: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Binding var isLaunching: Bool
    @State private var start: Date?

    func body(content: Content) -> some View {
        let visible = isLaunching && !reduceMotion && !voiceOver
        content
            .accessibilityHidden(visible)
            .overlayPreferenceValue(FanBounds.self) { anchor in
                if visible {
                    GeometryReader { proxy in
                        LaunchArtwork(size: proxy.size, destination: anchor.map { proxy[$0] }, start: start)
                    }
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.16)) { isLaunching = false } }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .statusBarHidden(visible)
            .task(id: visible && scenePhase == .active) {
                guard isLaunching else { return }
                guard visible, start == nil else {
                    isLaunching = false
                    return
                }
                guard scenePhase == .active else { return }
                start = Date()
                try? await Task.sleep(for: .milliseconds(1540))
                if !Task.isCancelled { isLaunching = false }
            }
    }
}

private struct LaunchArtwork: View {
    let size: CGSize
    let destination: CGRect?
    let start: Date?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: start == nil)) { frame in
            let time = start.map { frame.date.timeIntervalSince($0) } ?? 0
            let settle = progress(time, from: 0, to: 1.06)
            let travel = progress(time, from: 0.97, to: 1.52)
            let fade = progress(time, from: 1.16, to: 1.52)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let target = destination.map { CGPoint(x: $0.midX, y: $0.midY) } ?? center
            let diameter = min(size.width, size.height, 430) * 0.29
            let spinSize = 96 + (diameter - 96) * progress(time, from: 0, to: 0.58)
            let width = spinSize + ((destination?.width ?? diameter) - spinSize) * travel
            // Curve to the leading edge before revealing the dashboard controls.
            let x = center.x + (target.x - center.x) * travel * (2 - travel)
            let y = center.y + (target.y - center.y) * travel
            ZStack {
                Color("LaunchBackground").opacity(1 - fade)
                dial(diameter: diameter, time: time, phase: settle)
                    .position(center)
                Image("GPUFan")
                    .resizable()
                    .frame(width: width, height: width)
                    .brightness(scheme == .light ? -0.18 * fade : 0)
                    .rotationEffect(.degrees(-360 * (1 - settle)))
                    .opacity(destination == nil ? 1 - fade : 1)
                    .position(x: x, y: y)
            }
        }
    }

    private func progress(_ time: Double, from start: Double, to end: Double) -> Double {
        let t = min(max((time - start) / (end - start), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func dial(diameter: CGFloat, time: Double, phase: Double) -> some View {
        let appear = progress(time, from: 0, to: 0.32)
        let fade = progress(time, from: 0.73, to: 1.15)
        let mint = Color(red: 0.32, green: 0.93, blue: 0.79)
        return ZStack {
            Circle()
                .fill(RadialGradient(colors: [mint.opacity(0.19), .clear],
                                     center: .center, startRadius: 0, endRadius: diameter * 1.55))
                .frame(width: diameter * 3.1, height: diameter * 3.1)
            Canvas { context, size in
                context.translateBy(x: size.width / 2, y: size.height / 2)
                for index in 0..<60 {
                    let major = index.isMultiple(of: 5)
                    let length: CGFloat = major ? 8 : 4
                    let tick = CGRect(x: -0.75, y: -diameter * 0.72, width: 1.5, height: length)
                    let lit = Double(index) / 60 < phase
                    context.fill(Path(roundedRect: tick, cornerRadius: 0.75),
                                 with: .color(mint.opacity(lit ? (major ? 0.88 : 0.54) : 0.12)))
                    context.rotate(by: .degrees(6))
                }
            }
            .frame(width: 1.5 * diameter, height: 1.5 * diameter)
            .scaleEffect(0.88 + 0.12 * appear + 0.10 * fade)
        }
        .opacity(appear * (1 - fade))
    }
}
