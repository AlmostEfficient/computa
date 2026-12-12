import AppKit
import SwiftUI

/// Floating dictation pill. Appears instantly (no entrance animation), leaves with a ~120 ms fade.
/// Never takes focus: the user's text field stays key while they talk.
@MainActor @Observable final class OverlayModel {
    enum Phase { case listening, transcribing }
    var phase = Phase.listening
    /// Newest level first; drawn as a ripple from the centre bar outwards.
    var history = [Float](repeating: 0, count: 24)
    var onCancel: () -> Void = {}
    private var smoothed: Float = 0
    func push(_ level: Float) {
        // Fast attack, slow release, so speech reads as movement rather than flicker.
        smoothed = level > smoothed ? level : smoothed * 0.82 + level * 0.18
        history.removeLast(); history.insert(smoothed, at: 0)
    }
    func reset() { history = Array(repeating: 0, count: history.count); smoothed = 0; phase = .listening }
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class OverlayController {
    let model = OverlayModel()
    private let panel: OverlayPanel
    private static let size = NSSize(width: 216, height: 48)
    private var hiding = false

    init() {
        panel = OverlayPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.animationBehavior = .none
        let host = NSHostingView(rootView: OverlayView(model: model))
        host.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentView = host
    }

    func show() {
        hiding = false
        model.reset()
        // Bottom centre of the screen the pointer is on.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: (area.midX - Self.size.width / 2).rounded(), y: area.minY + 28))
        }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    func hide() {
        guard panel.isVisible, !hiding else { return }
        hiding = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hiding else { return }   // a new show() during the fade wins
                self.panel.orderOut(nil); self.hiding = false
            }
        })
    }
}

enum VisualizerStyle: String, CaseIterable {
    case midnight = "Midnight"
    case bloom = "Bloom"
    case mist = "Mist"

    var detail: String {
        switch self {
        case .midnight: "A mint waveform on charcoal"
        case .bloom: "A flowing ribbon in rose and violet"
        case .mist: "A quiet trail of dots on pearl"
        }
    }

    var colors: [Color] {
        switch self {
        case .midnight: [.mint, Color(red: 0.65, green: 1, blue: 0.86), .cyan]
        case .bloom: [Color(red: 1, green: 0.64, blue: 0.76), .pink, .purple]
        case .mist: [.indigo, .blue, .teal]
        }
    }
}

private struct OverlayView: View {
    let model: OverlayModel
    @AppStorage("visualizerStyle") private var style = VisualizerStyle.midnight

    var body: some View {
        Visualizer(style: style, history: model.history, listening: model.phase == .listening,
                   cancel: model.onCancel)
    }
}

struct Visualizer: View {
    let style: VisualizerStyle
    let history: [Float]
    var listening = true
    var cancel: (() -> Void)?
    @State private var hovering = false

    private var ink: Color { style == .mist ? .black : .white }
    private var surface: Color {
        switch style {
        case .midnight: Color(red: 0.065, green: 0.085, blue: 0.11)
        case .bloom: Color(red: 0.17, green: 0.075, blue: 0.16)
        case .mist: Color(red: 0.97, green: 0.98, blue: 1)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: listening ? "mic.fill" : "text.alignleft")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(style.colors[0])
                .frame(width: 28, height: 28)
                .background(style.colors[0].opacity(0.13), in: Circle())
                .accessibilityLabel(listening ? "Listening" : "Transcribing")
            Group {
                if listening {
                    wave
                } else {
                    Text("Transcribing…").font(.system(size: 13, weight: .medium))
                }
            }
            .frame(maxWidth: .infinity)
            if let cancel {
                Button(action: cancel) { closeIcon }
                    .buttonStyle(.plain)
                    .onHover { hovering = $0 }
                    .help("Cancel dictation")
                    .accessibilityLabel("Cancel dictation")
            } else { closeIcon }
        }
        .foregroundStyle(ink.opacity(0.9))
        .padding(.horizontal, 10)
        .frame(width: 216, height: 48)
        .background(LinearGradient(colors: [style.colors[0].opacity(0.09), .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .background(surface)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(ink.opacity(0.13)))
    }

    private var closeIcon: some View {
        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
            .frame(width: 28, height: 28)
            .background(ink.opacity(hovering ? 0.2 : 0.08), in: Circle())
            .contentShape(Circle())
    }

    private var wave: some View {
        Canvas { context, size in
            let mid = size.height / 2
            let paint = GraphicsContext.Shading.linearGradient(Gradient(colors: style.colors),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
            var path = Path()
            for index in 0...22 {
                let x = 4 + (size.width - 8) * CGFloat(index) / 22
                let age = style == .midnight ? abs(index - 11) : 22 - index
                let level = CGFloat(min(1, max(0, history[age])))
                switch style {
                case .midnight:
                    let half = 1.6 + 12 * level * (1 - CGFloat(age) / 16)
                    path.addRoundedRect(in: CGRect(x: x - 1.6, y: mid - half, width: 3.2, height: half * 2),
                                        cornerSize: CGSize(width: 1.6, height: 1.6))
                case .bloom:
                    let amplitude = (1.5 + 11 * level) * sin(.pi * CGFloat(index) / 22)
                    let y = amplitude * sin(CGFloat(index) * 0.73)
                    if index == 0 { path.move(to: CGPoint(x: x, y: mid)) }
                    path.addLine(to: CGPoint(x: x, y: mid + y))
                case .mist:
                    guard index.isMultiple(of: 2) else { continue }
                    let radius = 1.7 + level * 2.5
                    path.addEllipse(in: CGRect(x: x - radius, y: mid - radius - 7 * level,
                                              width: 2 * radius, height: 2 * radius))
                }
            }
            if style == .bloom {
                let stroke = StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                context.stroke(path, with: paint, style: stroke)
                context.opacity = 0.45
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                context.stroke(path, with: paint, style: stroke)
            } else { context.fill(path, with: paint) }
        }
        .frame(height: 30)
    }
}
