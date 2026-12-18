import AppKit
import SwiftTerm
import SwiftUI

@MainActor
final class TerminalBridge: ObservableObject {
    fileprivate weak var terminalView: ZerialTerminalView?

    @Published var isScrolledUp = false
    @Published var pendingPastePreview: ClipboardPreview?
    @Published var confirmPasteEnabled: Bool {
        didSet {
            UserDefaults.standard.set(confirmPasteEnabled, forKey: PreferenceKeys.confirmPaste)
        }
    }
    @Published var fontSize: CGFloat {
        didSet {
            UserDefaults.standard.set(Double(fontSize), forKey: PreferenceKeys.terminalFontSize)
            terminalView?.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
    }

    var onSendBytes: ((Data) -> Void)?

    init() {
        let defaults = UserDefaults.standard
        let saved = defaults.double(forKey: PreferenceKeys.terminalFontSize)
        self.fontSize = saved >= 9 && saved <= 28 ? CGFloat(saved) : 13
        let savedConfirmPaste = defaults.object(forKey: PreferenceKeys.confirmPaste) as? Bool
        self.confirmPasteEnabled = savedConfirmPaste ?? true
    }

    func attach(_ view: ZerialTerminalView) {
        self.terminalView = view
    }

    func confirmPendingPaste() {
        guard let preview = pendingPastePreview else { return }
        pendingPastePreview = nil
        terminalView?.performDirectPaste(text: preview.text)
        focus()
    }

    func cancelPendingPaste() {
        pendingPastePreview = nil
        focus()
    }

    func feed(_ data: Data) {
        guard !data.isEmpty, let terminalView else { return }
        let bytes = Array(data)
        terminalView.feed(byteArray: bytes[...])
    }

    func clear() {
        guard let terminalView else { return }
        let seq = Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8)
        terminalView.feed(byteArray: seq[...])
        isScrolledUp = false
    }

    func scrollToBottom() {
        guard let terminalView else { return }
        terminalView.scroll(toPosition: 1.0)
        isScrolledUp = false
    }

    func zoomIn() {
        fontSize = min(28, fontSize + 1)
    }

    func zoomOut() {
        fontSize = max(9, fontSize - 1)
    }

    func resetZoom() {
        fontSize = 13
    }

    func focus() {
        guard let terminalView, let window = terminalView.window else { return }
        window.makeFirstResponder(terminalView)
    }
}

struct TerminalViewWrapper: NSViewRepresentable {
    @ObservedObject var bridge: TerminalBridge
    let isConnected: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(bridge: bridge)
    }

    func makeNSView(context: Context) -> ZerialTerminalView {
        let terminalView = ZerialTerminalView(frame: .zero)
        terminalView.terminalDelegate = context.coordinator
        terminalView.bridge = bridge
        terminalView.isConnected = isConnected
        terminalView.font = NSFont.monospacedSystemFont(ofSize: bridge.fontSize, weight: .regular)
        terminalView.optionAsMetaKey = true

        applyCatppuccinMochaTheme(to: terminalView)
        bridge.attach(terminalView)
        return terminalView
    }

    func updateNSView(_ nsView: ZerialTerminalView, context: Context) {
        nsView.bridge = bridge
        nsView.isConnected = isConnected
        bridge.attach(nsView)
        if isConnected && !context.coordinator.wasConnected {
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
        context.coordinator.wasConnected = isConnected
    }

    private func applyCatppuccinMochaTheme(to view: TerminalView) {
        view.nativeBackgroundColor = NSColor(srgbRed: 0x1E / 255.0, green: 0x1E / 255.0, blue: 0x2E / 255.0, alpha: 1.0)
        view.nativeForegroundColor = NSColor(srgbRed: 0xCD / 255.0, green: 0xD6 / 255.0, blue: 0xF4 / 255.0, alpha: 1.0)
        view.caretColor = NSColor(srgbRed: 0x89 / 255.0, green: 0xB4 / 255.0, blue: 0xFA / 255.0, alpha: 1.0)

        // Catppuccin Mocha 16-color ANSI palette (0..15)
        let palette: [SwiftTerm.Color] = [
            Self.termColor(0x45, 0x47, 0x5A), // 0: Black (Surface1)
            Self.termColor(0xF3, 0x8B, 0xA8), // 1: Red
            Self.termColor(0xA6, 0xE3, 0xA1), // 2: Green
            Self.termColor(0xF9, 0xE2, 0xAF), // 3: Yellow
            Self.termColor(0x89, 0xB4, 0xFA), // 4: Blue
            Self.termColor(0xF5, 0xC2, 0xE7), // 5: Pink / Magenta
            Self.termColor(0x94, 0xE2, 0xD5), // 6: Teal / Cyan
            Self.termColor(0xBA, 0xC2, 0xDE), // 7: Subtext1 / White
            Self.termColor(0x58, 0x5B, 0x70), // 8: Bright Black (Surface2)
            Self.termColor(0xF3, 0x8B, 0xA8), // 9: Bright Red
            Self.termColor(0xA6, 0xE3, 0xA1), // 10: Bright Green
            Self.termColor(0xF9, 0xE2, 0xAF), // 11: Bright Yellow
            Self.termColor(0x89, 0xB4, 0xFA), // 12: Bright Blue
            Self.termColor(0xF5, 0xC2, 0xE7), // 13: Bright Magenta
            Self.termColor(0x94, 0xE2, 0xD5), // 14: Bright Cyan
            Self.termColor(0xCD, 0xD6, 0xF4)  // 15: Bright White (Text)
        ]
        view.installColors(palette)
    }

    private static func termColor(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> SwiftTerm.Color {
        SwiftTerm.Color(
            red: UInt16(r) * 257,
            green: UInt16(g) * 257,
            blue: UInt16(b) * 257
        )
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        let bridge: TerminalBridge
        var wasConnected = false

        init(bridge: TerminalBridge) {
            self.bridge = bridge
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}

        func setTerminalTitle(source: TerminalView, title: String) {}

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            bridge.onSendBytes?(Data(data))
        }

        func scrolled(source: TerminalView, position: Double) {
            let scrolledUp = source.canScroll && position < 0.995
            if bridge.isScrolledUp != scrolledUp {
                bridge.isScrolledUp = scrolledUp
            }
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) {
                NSWorkspace.shared.open(url)
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let str = String(data: content, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(str, forType: .string)
            }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

// MARK: - Custom TerminalView with Right-Click Menu & Paste Preview

@MainActor
final class ZerialTerminalView: TerminalView {
    weak var bridge: TerminalBridge?
    var isConnected: Bool = false

    override func paste(_ sender: Any) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            return
        }
        if isConnected, let bridge, bridge.confirmPasteEnabled, let preview = ClipboardPreview(text: text) {
            bridge.pendingPastePreview = preview
            return
        }
        super.paste(sender)
    }

    func performDirectPaste(text: String) {
        if NSPasteboard.general.string(forType: .string) == text {
            super.paste(self)
        } else {
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r")
            send(txt: normalized)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let hasSelection = selectionActive && !(getSelection()?.isEmpty ?? true)
        let copyItem = NSMenuItem(title: "Copy", action: #selector(contextCopy(_:)), keyEquivalent: "c")
        copyItem.keyEquivalentModifierMask = .command
        copyItem.target = self
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)

        let clipboardText = NSPasteboard.general.string(forType: .string) ?? ""
        let preview = ClipboardPreview(text: clipboardText)

        let pasteItem = NSMenuItem(
            title: preview?.menuTitle ?? "Paste",
            action: #selector(contextPaste(_:)),
            keyEquivalent: "v"
        )
        pasteItem.keyEquivalentModifierMask = .command
        pasteItem.target = self
        pasteItem.isEnabled = isConnected && preview != nil
        if #available(macOS 14.4, *) {
            if let preview {
                pasteItem.subtitle = preview.menuSubtitle
            } else {
                pasteItem.subtitle = "Clipboard is empty"
            }
        } else if let preview {
            pasteItem.title = "\(preview.menuTitle): \(preview.menuSubtitle)"
        }
        menu.addItem(pasteItem)

        let previewPasteItem = NSMenuItem(
            title: "Preview & Paste…",
            action: #selector(contextPreviewPaste(_:)),
            keyEquivalent: ""
        )
        previewPasteItem.target = self
        previewPasteItem.isEnabled = isConnected && preview != nil
        menu.addItem(previewPasteItem)

        menu.addItem(.separator())

        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.keyEquivalentModifierMask = .command
        selectAllItem.target = self
        menu.addItem(selectAllItem)

        let clearItem = NSMenuItem(title: "Clear Terminal", action: #selector(contextClear(_:)), keyEquivalent: "k")
        clearItem.keyEquivalentModifierMask = .command
        clearItem.target = self
        menu.addItem(clearItem)

        return menu
    }

    @objc private func contextCopy(_ sender: Any?) {
        copy(sender ?? self)
    }

    @objc private func contextPaste(_ sender: Any?) {
        guard isConnected,
              let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty else { return }
        performDirectPaste(text: text)
    }

    @objc private func contextPreviewPaste(_ sender: Any?) {
        guard isConnected,
              let text = NSPasteboard.general.string(forType: .string),
              let preview = ClipboardPreview(text: text) else { return }
        bridge?.pendingPastePreview = preview
    }

    @objc private func contextClear(_ sender: Any?) {
        bridge?.clear()
    }
}
