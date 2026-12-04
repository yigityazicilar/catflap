#if os(macOS)
import AppKit
import CatflapCore
import ServiceManagement

/// What the first-run setup shows, read fresh each time: whether clipboard history is on, and
/// where each macOS permission Catflap uses stands.
struct SetupState: Equatable, Sendable {
    /// Clipboard history collects copies (it is not paused).
    var history: Bool
    /// `allowed`, `denied`, `not_asked` or `unavailable`.
    var notifications: String
    /// NSPasteboard's access behaviour for Catflap: `default`, `ask`, `alwaysAllow`, `alwaysDeny`.
    var pasteboard: String
    /// LoginItem.state: `on`, `off`, `requires_approval`, `unavailable`.
    var login: String
}

@MainActor
protocol SetupWindowActions: AnyObject {
    func setupHistory(_ on: Bool)
    func setupAskNotifications()
    func setupLogin(_ on: Bool)
    /// The window closed, by Done or its close button: setup is not shown again by itself.
    func setupFinished()
    /// Read the state again; called while the window is open, so a change made in System
    /// Settings shows without reopening it.
    func setupRefresh()
}

/// The first-run setup: how to reach Catflap, what clipboard history keeps and the choice to
/// keep it, and each permission with its state and, where macOS allows, a way to change it.
/// Nothing is asked of macOS until the person presses the button for it, and Catflap's
/// transfers work whatever is declined here.
@MainActor
final class SetupWindowController: NSObject, NSWindowDelegate {
    weak var actions: SetupWindowActions?
    let window: NSWindow
    private let history = NSSwitch()
    private let historyNote = NSTextField(wrappingLabelWithString: "")
    private let notificationsNote = NSTextField(wrappingLabelWithString: "")
    private let notificationsButton = NSButton(title: "Allow Notifications", target: nil, action: nil)
    private let pasteboardNote = NSTextField(wrappingLabelWithString: "")
    private let pasteboardButton = NSButton(title: "Open Privacy Settings", target: nil, action: nil)
    private let login = NSSwitch()
    private let loginNote = NSTextField(wrappingLabelWithString: "")
    private let loginButton = NSButton(title: "Open Login Items", target: nil, action: nil)
    private var refresher: Timer?
    private(set) var shown: SetupState?

    var isOpen: Bool { window.isVisible }

    init(panelKeys: String) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520), styleMask: [.titled, .closable],
                          backing: .buffered, defer: true)
        super.init()
        window.title = "Welcome to Catflap"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        build(panelKeys: panelKeys)
    }

    private func heading(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return field
    }

    private func body(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.widthAnchor.constraint(equalToConstant: 470).isActive = true
        return field
    }

    private func small(_ field: NSTextField) -> NSTextField {
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.widthAnchor.constraint(equalToConstant: 470).isActive = true
        return field
    }

    private func build(panelKeys: String) {
        let reach = panelKeys.isEmpty ? "Click the cat in the menu bar to open the panel."
            : "Click the cat in the menu bar, or press \(panelKeys), to open the panel."
        let intro = body("Catflap sends text, links and files between your paired devices. It lives in the menu bar and has no Dock icon. "
            + reach + " To quit, choose Quit Catflap from the cat's menu.")

        history.target = self; history.action = #selector(historySwitched)
        history.setAccessibilityLabel("Keep clipboard history")
        let historyRow = NSStackView(views: [history, NSTextField(labelWithString: "Keep clipboard history")])
        historyRow.spacing = 8
        let historyText = body("With history on, Catflap keeps what you copy on this Mac, so you can send it later. It never reads "
            + "copies a password manager marks, and it skips things that look like passwords or keys unless you keep them. "
            + "Nothing leaves this Mac unless you send it, or turn on Follow for a device in Settings.")

        notificationsButton.target = self; notificationsButton.action = #selector(askNotifications)
        pasteboardButton.target = self; pasteboardButton.action = #selector(openPrivacy)
        login.target = self; login.action = #selector(loginSwitched)
        login.setAccessibilityLabel("Start Catflap at login")
        loginButton.target = self; loginButton.action = #selector(openLoginItems)
        let loginRow = NSStackView(views: [login, NSTextField(labelWithString: "Start Catflap at login"), loginButton])
        loginRow.spacing = 8

        let done = NSButton(title: "Done", target: self, action: #selector(donePressed))
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [small(NSTextField(wrappingLabelWithString:
            "You can change all of this later in Settings, and show this again from there.")), done])
        footer.spacing = 12

        let stack = NSStackView(views: [
            intro, NSBox.setupSeparator(),
            heading("Clipboard history"), historyText, historyRow, small(historyNote), NSBox.setupSeparator(),
            heading("Notifications"), body("Catflap tells you when something arrives, with Copy or Show in Finder on it."),
            notificationsButton, small(notificationsNote), NSBox.setupSeparator(),
            heading("Reading the clipboard"), small(pasteboardNote), pasteboardButton, NSBox.setupSeparator(),
            heading("Start at login"), loginRow, small(loginNote), NSBox.setupSeparator(),
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        window.contentView = stack
    }

    func show() {
        NSApplication.shared.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
        refresher?.invalidate()
        // System Settings changes no notification of ours, so look again while the window is up.
        refresher = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.actions?.setupRefresh() }
        }
        actions?.setupRefresh()
    }

    func close() { window.close() }

    func render(_ state: SetupState) {
        guard state != shown else { return }
        shown = state
        history.state = state.history ? .on : .off
        historyNote.stringValue = state.history ? "History is on." : "History is off: Catflap does not look at what you copy."

        notificationsButton.isHidden = false
        switch state.notifications {
        case "allowed":
            notificationsNote.stringValue = "Allowed."
            notificationsButton.isHidden = true
        case "denied":
            notificationsNote.stringValue = "Turned off in System Settings. Transfers still work; you see them in the panel instead."
            notificationsButton.title = "Open Notification Settings"
            notificationsButton.action = #selector(openNotifications)
        case "unavailable":
            notificationsNote.stringValue = "Available when Catflap runs from Catflap.app."
            notificationsButton.isHidden = true
        default:
            notificationsNote.stringValue = "macOS asks once when you press the button."
            notificationsButton.title = "Allow Notifications"
            notificationsButton.action = #selector(askNotifications)
        }

        switch state.pasteboard {
        case "alwaysDeny":
            pasteboardNote.stringValue = "macOS does not let Catflap read the clipboard, so clipboard history and sending a copy do not work. "
                + "Allow Catflap under Privacy & Security, Paste from Other Apps."
            pasteboardButton.isHidden = false
        case "alwaysAllow":
            pasteboardNote.stringValue = "Allowed. Catflap reads what you copy only while history is on, and when you paste into its panel."
            pasteboardButton.isHidden = true
        default:
            pasteboardNote.stringValue = "macOS may ask before Catflap first reads a copy. Catflap reads what you copy only while history is on, and when you paste into its panel."
            pasteboardButton.isHidden = false
        }

        loginButton.isHidden = state.login != "requires_approval"
        login.isEnabled = state.login != "unavailable"
        login.state = state.login == "on" || state.login == "requires_approval" ? .on : .off
        switch state.login {
        case "requires_approval": loginNote.stringValue = "Allow Catflap under General, Login Items, so it can start at login."
        case "unavailable": loginNote.stringValue = "Available when Catflap runs from Catflap.app."
        case "on": loginNote.stringValue = "Catflap starts when you log in."
        default: loginNote.stringValue = "Off: start Catflap from Applications when you want it."
        }
    }

    @objc private func historySwitched() { actions?.setupHistory(history.state == .on) }
    @objc private func askNotifications() { actions?.setupAskNotifications() }
    @objc private func loginSwitched() { actions?.setupLogin(login.state == .on) }
    @objc private func donePressed() { window.close() }

    @objc private func openNotifications() {
        let id = Bundle.main.bundleIdentifier ?? "io.github.yigityazicilar.Catflap"
        Self.open("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" + id)
    }
    @objc private func openPrivacy() { Self.open("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") }
    @objc private func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    func windowWillClose(_ notification: Notification) {
        refresher?.invalidate()
        refresher = nil
        actions?.setupFinished()
    }
}

private extension NSBox {
    static func setupSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}
#endif
