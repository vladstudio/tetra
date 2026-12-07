import AppKit
import MacAppKit

@MainActor
final class CommandPicker: PickerPanel<CommandItem> {
    static let shared = CommandPicker()

    private enum InputSource { case selection, clipboard, empty, unknown }
    /// Decided when the picker opens and honored at pick time: the clipboard
    /// is never used as input when a selection was seen.
    private var inputSource: InputSource = .empty

    init() {
        super.init(title: "Transform", placeholder: "Search commands or type a prompt…",
                   searchKey: "CommandPicker.lastSearch")
        dismissOnResignKey = true
        setFilter { query, commands in
            let q = query.lowercased()
            return commands.compactMap { c -> (CommandItem, Int)? in
                Fuzzy.score(query: q, target: c.name.lowercased()).map { (c, $0) }
            }
            .sorted { $0.1 > $1.1 }.map { $0.0 }
        }
        onPick { [weak self] _, command in
            self?.run(command: command.name, prefix: nil)
        }
        onEmptyPick(title: "Run custom prompt", icon: "sparkles") { [weak self] query in
            self?.runCustom(query)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func showFromMenu() {
        guard Permissions.isGranted(.accessibility) else {
            Permissions.openSettings(.accessibility)
            return
        }
        let commands = CommandRunner.shared.listCommandItems()
        guard !commands.isEmpty else { return }

        // AX answers synchronously for most apps. AX-blind ones (VS Code,
        // Electron, browsers) expose nothing, so start from an honest
        // "unknown" and refine with a pid-targeted copy-probe moments after
        // the panel shows — no frontmost race, no delay before showing.
        if let app = AppDelegate.previousApp, let text = Self.axSelectedText(in: app) {
            decide(.selection, text)
        } else if let app = AppDelegate.previousApp {
            decide(.unknown, nil)
            Task { [weak self] in
                let found = await ContextCapture.probeSelection(in: app)
                guard let self, self.isVisible else { return }
                if let found {
                    self.decide(.selection, found)
                } else {
                    let (source, text) = Self.withoutSelection()
                    self.decide(source, text)
                }
            }
        } else {
            let (source, text) = Self.withoutSelection()
            decide(source, text)
        }
        show(items: commands)
    }

    /// State when no selection was found: clipboard (if enabled and
    /// non-empty), else "nothing" — or selection-only mode when the fallback
    /// is disabled (the old behavior).
    private static func withoutSelection() -> (InputSource, String?) {
        guard ConfigManager.shared.config.clipboardFallback else { return (.selection, nil) }
        if let text = clipboardText() { return (.clipboard, text) }
        return (.empty, nil)
    }

    private func decide(_ source: InputSource, _ text: String?) {
        inputSource = source
        let preview = text.map { " · \(Self.snippet(of: $0))" } ?? ""
        switch source {
        case .selection:
            setFooter(icon: "text.cursor", text: "Selection\(preview)")
        case .clipboard:
            setFooter(icon: "doc.on.clipboard", text: "Clipboard\(preview)")
        case .empty:
            setFooter(icon: "info.circle", text: "Select or copy text to transform")
        case .unknown:
            setFooter(icon: "text.cursor", text: "Transform")
        }
    }

    // MARK: - Cell rendering

    private static let commandCellID = NSUserInterfaceItemIdentifier("command")
    private static let kindTagID = NSUserInterfaceItemIdentifier("kind")

    override func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let item = filtered[row]
        let iconName = item.kind == .prompt ? "sparkles" : "terminal"
        let icon = NSImage(systemSymbolName: iconName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        let kindText = item.kind == .prompt ? "Prompt" : "Script"

        if let cell = tv.makeView(withIdentifier: Self.commandCellID, owner: nil) as? NSTableCellView {
            cell.imageView?.image = icon
            cell.textField?.stringValue = item.name
            (cell.subviews.first { $0.identifier == Self.kindTagID } as? NSTextField)?.stringValue = kindText
            return cell
        }

        let cell = NSTableCellView()
        cell.identifier = Self.commandCellID

        let iv = NSImageView()
        iv.image = icon
        iv.contentTintColor = .secondaryLabelColor
        iv.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(iv)
        cell.imageView = iv

        let tf = NSTextField(labelWithString: item.name)
        tf.font = .systemFont(ofSize: 14, weight: .regular)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(tf)
        cell.textField = tf

        let kind = NSTextField(labelWithString: kindText)
        kind.identifier = Self.kindTagID
        kind.font = .systemFont(ofSize: 11, weight: .regular)
        kind.textColor = .tertiaryLabelColor
        kind.alignment = .right
        kind.setContentHuggingPriority(.required, for: .horizontal)
        kind.setContentCompressionResistancePriority(.required, for: .horizontal)
        kind.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(kind)

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16),
            iv.heightAnchor.constraint(equalToConstant: 16),

            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 8),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            kind.leadingAnchor.constraint(greaterThanOrEqualTo: tf.trailingAnchor, constant: 8),
            kind.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            kind.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// Selected text on the focused element of `app`, or nil when there is
    /// none (whitespace-only counts as none). Works on background apps — no
    /// keystrokes, no focus changes. Apps that don't expose the attribute are
    /// indistinguishable from "no selection" here; the Cmd+C probe at pick
    /// time still finds their selection.
    private static func axSelectedText(in app: NSRunningApplication) -> String? {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success else { return nil }
        let el = focusedRef as! AXUIElement
        var selRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &selRef) == .success,
              let text = selRef as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// The clipboard's text, or nil if it holds none (or only whitespace).
    private static func clipboardText() -> String? {
        guard let text = NSPasteboard.general.string(forType: .string) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// One-line preview for the title: newlines and runs of whitespace
    /// flattened to single spaces, ellipsis when cut short.
    private static func snippet(of text: String) -> String {
        let flat = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard flat.count > 40 else { return flat }
        return String(flat.prefix(40)) + "…"
    }

    // MARK: - Running

    /// Runs `command` on the captured input. Priority is strict: selected text
    /// first; the clipboard is only consulted when the capture finds no
    /// selection — and never when the picker saw one at open time, even if the
    /// recapture then fails. `prefix` (the Custom command) prepends the typed
    /// query to the captured text.
    private func run(command: String, prefix: String?) {
        AppDelegate.previousApp?.activate()
        Task {
            await Self.waitUntilFrontmost()
            var text = await ContextCapture.captureSelected() ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               inputSource != .selection,
               ConfigManager.shared.config.clipboardFallback {
                text = Self.clipboardText() ?? ""
            }
            if let prefix {
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    NSSound.beep()
                    return
                }
                text = prefix + "\n\n" + text
            } else if text.isEmpty, inputSource == .selection {
                NSSound.beep() // saw a selection at open but couldn't recapture it
            }
            await runCommand(command: command, text: text)
        }
    }

    /// Custom fallback: the typed query acts as an inline instruction and the
    /// selection is the payload, fed to the hidden `Custom.prompt.md`.
    private func runCustom(_ query: String) {
        guard !query.isEmpty else { return }
        let file = CommandRunner.shared.commandsDir
            .appendingPathComponent(CommandRunner.customFileName)
        guard FileManager.default.fileExists(atPath: file.path) else {
            NSSound.beep()
            AppStatus.shared.lastError = "Custom command not found: \(file.path)"
            return
        }
        run(command: "Custom", prefix: query)
    }

    /// `activate()` is async and cooperative — capturing too early misses the
    /// AX selection and fires the Cmd+C probe into the void, which let the old
    /// clipboard win over a real selection. Poll until the target app is
    /// frontmost, bounded so a failed activation costs half a second at most.
    private static func waitUntilFrontmost() async {
        guard let app = AppDelegate.previousApp else { return }
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline,
              NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }
}
