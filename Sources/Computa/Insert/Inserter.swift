import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Inserts text at the user's cursor by pasting: save the clipboard, put the text on it,
/// send ⌘V to the frontmost app, then restore the clipboard.
///
/// Setting kAXSelectedTextAttribute is not used: Chrome, Electron apps and terminals report
/// success without inserting anything. Pasting works wherever ⌘V does.
@MainActor enum Inserter {
    private static let maxSnapshotBytes = 8 * 1024 * 1024
    private static var pendingOriginal: [[(NSPasteboard.PasteboardType, Data)]]?
    private static var ourChangeCount: Int?
    private static var restoreTask: Task<Void, Never>?

    static func insert(_ raw: String, into _: Focus?) -> String {
        guard let text = Transcript.cleaned(raw) else { return "No speech detected" }
        let pasteboard = NSPasteboard.general
        let originalCount = pasteboard.changeCount
        let reusingPending = restoreTask != nil && ourChangeCount == originalCount
        if !reusingPending {
            guard let saved = snapshot(pasteboard), pasteboard.changeCount == originalCount else {
                return "Clipboard preserved — copy your transcript from History"
            }
            pendingOriginal = saved
        }
        if IsSecureEventInputEnabled() {
            pendingOriginal = nil
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            return "Copied — press ⌘V to insert (secure input is on)"
        }
        restoreTask?.cancel()
        restoreTask = nil

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let ours = pasteboard.changeCount
        ourChangeCount = ours
        postCommandV()
        // Apps read the pasteboard asynchronously after ⌘V (Electron especially), so restore later,
        // and only if nothing else has written to the clipboard in the meantime.
        restoreTask = Task {
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard pasteboard.changeCount == ours else {
                pendingOriginal = nil; ourChangeCount = nil; restoreTask = nil
                return
            }
            if let saved = pendingOriginal { restore(saved, to: pasteboard) }
            pendingOriginal = nil; ourChangeCount = nil; restoreTask = nil
        }
        return "Inserted"
    }

    private static func postCommandV() {
        let source = CGEventSource(stateID: .privateState)
        // Neutralise any modifiers still physically held (e.g. ⌃⇧ from the hotkey) so the app sees plain ⌘V.
        for (key, down) in [(CGKeyCode(kVK_ANSI_V), true), (CGKeyCode(kVK_ANSI_V), false)] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    nonisolated static func typesToSnapshot(from types: [NSPasteboard.PasteboardType]) -> [NSPasteboard.PasteboardType] {
        let jpeg = NSPasteboard.PasteboardType("public.jpeg")
        let hasCompactImage = types.contains(.png) || types.contains(jpeg)
        let filtered = types.enumerated().filter { _, type in
            let raw = type.rawValue
            if raw.hasPrefix("dyn.") || raw.hasPrefix("com.apple.pasteboard.promised-") || raw.hasPrefix("com.apple.NSFilePromise") {
                return false
            }
            if raw == "org.nspasteboard.TransientType" || raw == "org.nspasteboard.ConcealedType" {
                return false
            }
            if hasCompactImage && type == .tiff { return false }
            return true
        }
        return filtered.sorted { lhs, rhs in
            let lPriority = typePriority(lhs.element)
            let rPriority = typePriority(rhs.element)
            return lPriority != rPriority ? lPriority < rPriority : lhs.offset < rhs.offset
        }.map(\.element)
    }

    private nonisolated static func typePriority(_ type: NSPasteboard.PasteboardType) -> Int {
        let raw = type.rawValue
        if type == .string || type == .URL || raw.hasPrefix("public.utf") || raw.hasPrefix("public.text") || raw.hasPrefix("public.url") || raw == "NSStringPboardType" {
            return 0
        }
        if type == .rtf || type == .rtfd || type == .html || raw.hasPrefix("public.rtf") || raw.hasPrefix("public.html") {
            return 1
        }
        return 2
    }

    // Leave private, temporary and promised contents in their owner's hands.
    static func snapshot(_ pasteboard: NSPasteboard, maxTotalBytes: Int = maxSnapshotBytes) -> [[(NSPasteboard.PasteboardType, Data)]]? {
        guard let items = pasteboard.pasteboardItems else { return nil }
        guard !items.isEmpty || pasteboard.types?.isEmpty != false else { return nil }
        for type in items.flatMap(\.types) + (pasteboard.types ?? []) {
            let name = type.rawValue
            if name == "org.nspasteboard.ConcealedType" || name == "org.nspasteboard.TransientType"
                || name.hasPrefix("com.apple.pasteboard.promised-") || name.hasPrefix("com.apple.NSFilePromise") {
                return nil
            }
        }
        var remaining = maxTotalBytes
        var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
        for item in items {
            var entries: [(NSPasteboard.PasteboardType, Data)] = []
            for type in typesToSnapshot(from: item.types) {
                guard let data = item.data(forType: type), data.count <= remaining else { return nil }
                remaining -= data.count
                entries.append((type, data))
            }
            guard !entries.isEmpty else { return nil }
            saved.append(entries)
        }
        return saved
    }
    private static func restore(_ items: [[(NSPasteboard.PasteboardType, Data)]], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let nonEmpty = items.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        pasteboard.writeObjects(nonEmpty.map { entries in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        })
    }
}
