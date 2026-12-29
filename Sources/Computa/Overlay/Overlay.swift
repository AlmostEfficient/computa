import AppKit
import SwiftUI

/// Floating dictation pill. Appears instantly (no entrance animation), leaves with a ~120 ms fade.
/// Never takes focus: the user's text field stays key while they talk.
@MainActor @Observable final class OverlayModel {
    enum Phase: Equatable {
        case listening
        case transcribing(String = "Transcribing…")
        case error(String)
        case info(String)
    }
    var phase = Phase.listening
    /// Newest level first; drawn as a ripple from the centre bar outwards.
    var history = [Float](repeating: 0, count: 24)
    var onCancel: () -> Void = {}
    var onErrorTap: () -> Void = {}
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
    private static let normalSize = NSSize(width: 216, height: 48)
    private static let errorSize = NSSize(width: 288, height: 48)
    private var hiding = false
    private var autoHideTask: Task<Void, Never>?

    init() {
        panel = OverlayPanel(contentRect: NSRect(origin: .zero, size: Self.normalSize),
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
        host.frame = NSRect(origin: .zero, size: Self.normalSize)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
    }

    private func position(size: NSSize) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrame(NSRect(x: (area.midX - size.width / 2).rounded(), y: area.minY + 28,
                                  width: size.width, height: size.height), display: true)
        }
    }

    func show() {
        autoHideTask?.cancel(); autoHideTask = nil
        hiding = false
        model.reset()
        position(size: Self.normalSize)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    func showError(_ message: String, duration: TimeInterval = 4.5) {
        autoHideTask?.cancel(); autoHideTask = nil
        hiding = false
        model.phase = .error(message)
        position(size: Self.errorSize)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        autoHideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            self?.hide()
        }
    }

    func showInfo(_ message: String, duration: TimeInterval = 3.0) {
        autoHideTask?.cancel(); autoHideTask = nil
        hiding = false
        model.phase = .info(message)
        position(size: Self.errorSize)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        autoHideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            self?.hide()
        }
    }

    func hide() {
        autoHideTask?.cancel(); autoHideTask = nil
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
        Visualizer(style: style, history: model.history, phase: model.phase,
                   cancel: model.onCancel, onErrorTap: model.onErrorTap)
    }
}

struct Visualizer: View {
    let style: VisualizerStyle
    let history: [Float]
    var phase: OverlayModel.Phase = .listening
    var cancel: (() -> Void)?
    var onErrorTap: (() -> Void)?
    @State private var hovering = false

    private var isError: Bool {
        if case .error = phase { return true }
        return false
    }
    private var isBanner: Bool {
        switch phase {
        case .error, .info: true
        case .listening, .transcribing: false
        }
    }
    private var accent: Color {
        switch phase {
        case .error: .orange
        case .info: .green
        case .listening, .transcribing: style.colors[0]
        }
    }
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
            Image(systemName: iconName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.15), in: Circle())
                .accessibilityLabel(iconLabel)
            Group {
                switch phase {
                case .listening:
                    wave
                case .transcribing(let label):
                    Text(label).font(.system(size: 13, weight: .medium)).lineLimit(1)
                case .error(let message), .info(let message):
                    if let onErrorTap {
                        Button(action: onErrorTap) {
                            Text(message).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                        }.buttonStyle(.plain)
                    } else {
                        Text(message).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            if let cancel {
                Button(action: cancel) { closeIcon }
                    .buttonStyle(.plain)
                    .onHover { hovering = $0 }
                    .help(isBanner ? "Dismiss" : "Cancel dictation")
                    .accessibilityLabel(isBanner ? "Dismiss" : "Cancel dictation")
            } else { closeIcon }
        }
        .foregroundStyle(ink.opacity(0.92))
        .padding(.horizontal, 10)
        .frame(width: isBanner ? 288 : 216, height: 48)
        .background(LinearGradient(colors: [accent.opacity(isBanner ? 0.16 : 0.09), .clear],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .background(surface)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(isError ? Color.orange.opacity(0.45) : isBanner ? Color.green.opacity(0.4) : ink.opacity(0.13)))
    }

    private var iconName: String {
        switch phase {
        case .listening: "mic.fill"
        case .transcribing: "text.alignleft"
        case .error: "exclamationmark.triangle.fill"
        case .info: "checkmark.circle.fill"
        }
    }

    private var iconLabel: String {
        switch phase {
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .error: "Error"
        case .info: "Recovered"
        }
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
