import SwiftUI

enum AppPage: String, CaseIterable {
    case history = "History"
    case dictation = "Dictation"
    case visualizer = "Visualizer"
    case permissions = "Permissions"
    case diagnostics = "Diagnostics"

    var icon: String {
        switch self {
        case .history: "clock.arrow.circlepath"
        case .dictation: "mic"
        case .visualizer: "waveform"
        case .permissions: "lock.shield"
        case .diagnostics: "stethoscope"
        }
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var hints = ""
    @AppStorage("visualizerStyle") private var style = VisualizerStyle.midnight
    private var needsSetup: Bool {
        !model.micGranted || !model.accessibilityGranted || !model.inputMonitoringGranted || model.setupFailed
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 9) {
                    Image(systemName: "waveform").font(.title3.bold()).foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(.teal.gradient, in: RoundedRectangle(cornerRadius: 9))
                    Text("Computa").font(.system(size: 19, weight: .bold, design: .rounded))
                }.padding(.leading, 16).padding(.top, 20)
                List(selection: $model.page) {
                    ForEach(AppPage.allCases, id: \.self) { page in
                        HStack {
                            Label(page.rawValue, systemImage: page.icon)
                            Spacer()
                            if page == .permissions && needsSetup {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                            }
                        }.padding(.vertical, 5).tag(page)
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden)
                VStack(alignment: .leading, spacing: 8) {
                    Label(model.hotkeyName, systemImage: "keyboard").font(.headline)
                    Text(model.toggleMode ? "Press to start or stop" : "Hold to dictate")
                        .font(.callout).foregroundStyle(.secondary)
                    if needsSetup {
                        Button("Review permissions") { model.page = .permissions }
                    }
                }.padding(16)
            }.frame(width: 198).background(.regularMaterial)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(model.page.rawValue).font(.system(size: 24, weight: .bold, design: .rounded))
                    Spacer()
                    if model.busy { Button("Cancel Dictation") { model.cancel() } }
                }.padding(.horizontal, 24).padding(.vertical, 20)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Divider()
                HStack(spacing: 8) {
                    Circle().fill(model.recording ? Color.pink : model.ready ? .green : .orange)
                        .frame(width: 7, height: 7)
                    Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                }.padding(.horizontal, 24).padding(.vertical, 12)
            }
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(minWidth: 740, minHeight: 520)
        .tint(.teal)
        .onAppear {
            model.onOpenHistory = { openWindow(id: "main"); NSApp.activate() }
            NSApp.activate(); model.refreshPermissions(); model.refreshEndgameHealth()
        }
        .onDisappear { stopDebugging() }
        .onChange(of: model.page) { stopDebugging() }
    }

    private func stopDebugging() {
        model.keyFeedEnabled = false
        if model.recordingHotkey { model.cancelHotkeyChange() }
    }

    @ViewBuilder private var detail: some View {
        switch model.page {
        case .history: HistoryView(model: model)
        case .diagnostics:
            VStack(spacing: 16) {
                testSection.padding(.horizontal, 24)
                KeyFeed(model: model)
            }
        default:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.page == .dictation {
                        SettingsGroup("Transcription") {
                            Toggle("Clean up dictation", isOn: $model.cleanup)
                                .toggleStyle(.switch).controlSize(.small)
                            Text("Gemini removes fillers and follows spoken corrections. Turn this off to keep intentional repetitions.")
                                .font(.callout).foregroundStyle(.secondary)
                            Divider().padding(.vertical, 4)
                            Toggle("Multilingual dictation", isOn: $model.multilingual)
                                .toggleStyle(.switch).controlSize(.small)
                            Text(model.multilingual ? "Automatically detect the spoken language." : "English only. Computa skips results that look like another language.")
                                .font(.callout).foregroundStyle(.secondary)
                            Divider().padding(.vertical, 4)
                            Text("Recognition hints").fontWeight(.medium)
                            Text("Gemini receives these spellings as suggestions. Separate them with commas. Vocabulary replacements stay on this Mac.")
                                .font(.callout).foregroundStyle(.secondary)
                            HStack {
                                TextField("Names, slang, technical terms", text: $hints)
                                    .onAppear { hints = model.recognitionHints }
                                Button("Apply") { model.recognitionHints = hints }
                                    .disabled(hints == model.recognitionHints || RecognitionOptions.parseHints(hints).count > 1000)
                            }
                            if RecognitionOptions.parseHints(hints).count > 1000 {
                                Text("Use up to 1,000 hints.").foregroundStyle(.orange)
                            }
                        }
                        backupSection
                        hotkeySection
                        dictationSection
                    } else if model.page == .permissions {
                        permissionsSection
                    } else {
                        visualizers
                    }
                }.padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
    }

    private var visualizers: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose how Computa looks while you speak.").foregroundStyle(.secondary)
            ForEach(VisualizerStyle.allCases, id: \.self) { option in
                Button {
                    style = option
                } label: {
                    HStack(spacing: 16) {
                        Visualizer(style: option, history: [0.8, 0.58, 0.95, 0.52, 0.34, 0.75, 0.64, 0.3, 0.13, 0.53, 0.35, 0.12,
                                                           0.36, 0.7, 0.86, 0.6, 0.36, 0.26, 0.67, 0.9, 0.55, 0.3, 0.12, 0.1])
                            .shadow(color: .black.opacity(0.12), radius: 5, y: 3)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(option.rawValue).font(.headline)
                            Text(option.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: style == option ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(style == option ? Color.teal : .secondary)
                    }
                    .padding(16).frame(minHeight: 96)
                    .background(Color.teal.opacity(style == option ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(style == option ? Color.teal : .secondary.opacity(0.2)))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(option.rawValue)
                    .accessibilityAddTraits(style == option ? .isSelected : [])
            }
        }
    }

    private var backupSection: some View {
        SettingsGroup("Smart Failover & Endgame Backup") {
            Toggle("Race Endgame GPU backup after 1 second", isOn: $model.endgameBackupEnabled)
                .toggleStyle(.switch).controlSize(.small)
            Text("If Gemini takes over 1 second or errors, Computa races the permanent GPU model on endgame in parallel and falls back to cloud batch if needed. Every dictation is saved to disk until transcribed and heals automatically after outages.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Circle()
                    .fill(model.endgameHealth.ready ? Color.green : model.checkingEndgame ? .orange : .secondary)
                    .frame(width: 8, height: 8)
                Text(model.endgameHealth.ready
                     ? "Endgame GPU ready (\(model.endgameHealth.model ?? "Whisper"))"
                     : model.checkingEndgame ? "Checking Endgame GPU…" : "Endgame GPU off (running cloud-only)")
                    .font(.callout)
                Spacer()
                Button("Check Now") { model.refreshEndgameHealth() }
                    .controlSize(.small)
                    .disabled(model.checkingEndgame)
            }
            .padding(.top, 2)
        }
    }

    private var hotkeySection: some View {
        SettingsGroup("Keyboard shortcut") {
            HStack {
                Text(model.recordingHotkey ? "Press keys…" : model.hotkeyName)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(model.recordingHotkey ? Color.pink.opacity(0.18) : Color.secondary.opacity(0.12)))
                Spacer()
                if model.recordingHotkey {
                    Button("Cancel") { model.cancelHotkeyChange() }
                } else {
                    Button("Change…") { model.changeHotkey() }
                }
            }
            Picker("", selection: Binding(get: { model.toggleMode }, set: { model.toggleMode = $0 })) {
                Text("Hold to talk").tag(false)
                Text("Press to toggle").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(model.recordingHotkey
                 ? "Press a key or combination, or press and release a lone modifier (Right ⌥, Fn…). Esc cancels."
                 : model.toggleMode ? "Press once to start, press again to stop and insert." : "Hold it to dictate, release to insert.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text("Presets").font(.caption).foregroundStyle(.secondary)
                Button("⌃⇧ Page Down") { model.setHotkey(.ctrlShiftPageDown) }
                Button("Right ⌥") { model.setHotkey(.rightOption) }
                Button("Fn") { model.setHotkey(HotkeyBinding(keyCode: 63, modifiers: 0, isModifier: true)) }
            }
            .controlSize(.small)
        }
    }

    private var dictationSection: some View {
        SettingsGroup("Microphone and vocabulary") {
            Toggle(isOn: Binding(get: { model.warmMic }, set: { model.warmMic = $0 })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep mic warm for 30 s").font(.system(size: 12, weight: .medium))
                    Text("Back-to-back dictations keep their first word. The orange mic dot stays on meanwhile.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
            Text("Vocabulary — one per line, `Term: misheard, misheard`").font(.system(size: 12, weight: .medium)).padding(.top, 4)
            TextEditor(text: Binding(get: { model.vocabularyText }, set: { model.vocabularyText = $0 }))
                .font(.system(size: 12, design: .monospaced))
                .frame(height: 70)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
            Text("Esc cancels a dictation. Capture starts when the full shortcut is pressed.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var permissionsSection: some View {
        SettingsGroup("System access") {
            PermissionRow(title: "Microphone", detail: "To hear you", granted: model.micGranted) { model.requestMicrophone() }
            PermissionRow(title: "Input Monitoring", detail: "To see the hotkey", granted: model.inputMonitoringGranted) { model.requestInputMonitoring() }
            PermissionRow(title: "Accessibility", detail: "To type text and block the hotkey from apps", granted: model.accessibilityGranted) { model.requestAccessibility() }
            HStack {
                Text("Key listener").font(.system(size: 12))
                Spacer()
                Text(model.tapMode.rawValue).font(.system(size: 11)).foregroundStyle(model.tapMode == .active ? .green : model.tapMode == .none ? .red : .orange)
                Button("Reinstall") { model.reinstallTap() }.controlSize(.small)
            }
            if model.setupFailed { Button("Retry microphone setup") { model.retrySetup() }.controlSize(.small) }
            Text("After granting in System Settings, macOS may need Computa relaunched.").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var testSection: some View {
        SettingsGroup("Test dictation") {
            HStack {
                Button(model.recording ? "Stop" : "Start dictation") { model.recording ? model.keyUp(nil) : model.keyDown(nil) }
                    .disabled(!model.ready)
                Button("Timing log") { NSWorkspace.shared.open(model.telemetry.url) }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
        }
    }
}

private struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).padding(.bottom, 4)
            content
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.065), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PermissionRow: View {
    let title: String, detail: String, granted: Bool
    let action: () -> Void
    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(granted ? .green : .red)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if !granted { Button("Grant") { action() }.controlSize(.small) }
        }
    }
}

private struct KeyFeed: View {
    let model: AppModel
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("LIVE KEY EVENTS").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Toggle("Debug feed", isOn: Binding(get: { model.keyFeedEnabled }, set: { model.keyFeedEnabled = $0 })).controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if model.keyLog.isEmpty {
                VStack(spacing: 6) {
                    Text(!model.keyFeedEnabled ? "Key-event logging is off" : model.tapMode == .none ? "Not listening to keys" : "Press any key")
                        .font(.system(size: 13, weight: .medium))
                    Text("Enable the debug feed only when diagnosing a shortcut. Dictation works with it off.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.keyLog.indices, id: \.self) { index in
                            let event = model.keyLog[index]
                            HStack(spacing: 8) {
                                Text(Self.time.string(from: event.time)).foregroundStyle(.secondary)
                                Text(event.kind).frame(width: 44, alignment: .leading).foregroundStyle(.secondary)
                                Text(event.modifiers + event.key).fontWeight(.medium)
                                Spacer()
                                Text("code \(event.keyCode)").foregroundStyle(.secondary)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .padding(.horizontal, 14).padding(.vertical, 4)
                            .background(event.matched ? Color.pink.opacity(0.18) : .clear)
                        }
                    }
                }
            }
        }
    }
}
