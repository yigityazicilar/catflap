#if os(macOS)
import AppKit
import CatflapCore
import Foundation

enum MacFollowFailure: Error { case failed, partialOrUncertain }

/// Work that belongs to one adapter lifetime, including answers whose question window is
/// already gone. Retiring a lifetime refuses new work for it, then cancels and joins the rest.
final class MacFollowTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: (UUID, Task<Void, Never>)] = [:]
    private var retired: Set<UUID> = []
    func launch(lifetime: UUID, _ body: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard !retired.contains(lifetime) else { return }
            let id = UUID()
            let task = Task { await body(); self.finished(id) }
            tasks[id] = (lifetime, task)
        }
    }
    private func finished(_ id: UUID) { lock.withLock { tasks[id] = nil } }
    func retire(_ lifetime: UUID) async {
        let owned = lock.withLock {
            retired.insert(lifetime)
            return tasks.values.filter { $0.0 == lifetime }.map(\.1)
        }
        for task in owned { task.cancel() }
        for task in owned { await task.value }
    }
}

/// The production Follow adapter for the agent's AppKit lifetime, independent of the panel.
/// Native state lives on the main actor, and every effect happens synchronously inside its
/// lease's commit: the pasteboard write, the question window, the URL handed to the browser.
@MainActor
final class MacFollowAdapter: FollowPlatform {
    private let follow: FollowService
    private let board: NSPasteboard
    private let deviceName: @Sendable (String) async -> String
    private let open: @MainActor (URL) -> Bool
    let tasks = MacFollowTasks()
    private var retired: Set<UUID> = []
    private var prompts: [String: FollowPromptWindow] = [:]

    /// Tests pass a private pasteboard, a recording opener and a fixed name.
    init(follow: FollowService, board: NSPasteboard = .general,
         deviceName: @escaping @Sendable (String) async -> String,
         open: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.follow = follow; self.board = board; self.deviceName = deviceName; self.open = open
    }

    /// The paired device's name from the agent's own device list.
    nonisolated static func names(from runtime: AgentRuntime) -> @Sendable (String) async -> String {
        { id in
            let response = await runtime.handle(ControlRequest("devices"))
            return (try? response.decode([DeviceSummary].self))?.first { $0.id == id }?.name ?? "the paired device"
        }
    }

    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        guard !retired.contains(lease.lifetimeID) else { return .rejected }
        // Prepared before the commit: the commit itself is the one pasteboard write.
        let item = try PasteboardWriter.followItem(content, origin: origin)
        let board = board
        return lease.commit { PasteboardWriter.publish([item], to: board) }
    }

    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        let name = await deviceName(prompt.deviceID)
        guard !retired.contains(lease.lifetimeID) else { return .rejected }
        let lifetime = lease.lifetimeID
        let window = FollowPromptWindow(prompt: prompt, name: name, lifetime: lifetime) { [weak self] allow in
            self?.answer(prompt, allow: allow, lifetime: lifetime)
        }
        let result = lease.commit {
            // A replayed question replaces its own window rather than stacking a second one.
            withdraw(id: prompt.id, lifetime: lifetime)
            prompts[prompt.id] = window
            window.present()
        }
        if result == .rejected { window.discard() }
        return result
    }

    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult {
        guard let normalized = LinkNormalizer.normalize(url.absoluteString), normalized == url else { throw MacFollowFailure.failed }
        guard !retired.contains(lease.lifetimeID) else { return .rejected }
        let open = open
        // NSWorkspace hands the URL to the default browser before it returns; a later fence
        // cannot take that back, and a refusal is reported, not retried.
        return try lease.commit { guard open(normalized) else { throw MacFollowFailure.partialOrUncertain } }
    }

    func withdrawPrompt(id: String, lifetime: UUID) async { withdraw(id: id, lifetime: lifetime) }

    func retire(lifetime: UUID) async {
        retired.insert(lifetime)
        for (id, window) in Array(prompts) where window.lifetime == lifetime { withdraw(id: id, lifetime: lifetime) }
        await tasks.retire(lifetime)
    }

    /// Questions showing now, for tests and `ui state`.
    var shownPrompts: [String] { prompts.keys.sorted() }
    func lifetime(of promptID: String) -> UUID? { prompts[promptID]?.lifetime }
    /// The window's close button, as a person would press it.
    func closeQuestionForTesting(_ promptID: String) { prompts[promptID]?.panel.close() }

    /// What a click on the question's button does; tests call it in place of a click.
    func answer(_ prompt: FollowPrompt, allow: Bool, lifetime: UUID) {
        guard prompts[prompt.id]?.lifetime == lifetime else { return }
        withdraw(id: prompt.id, lifetime: lifetime)
        let follow = follow
        tasks.launch(lifetime: lifetime) {
            // The core checks identity, deadline and permission epoch again.
            do { try await follow.answer(id: prompt.id, allow: allow) }
            catch { await follow.noteFailure(error) }
        }
    }

    private func withdraw(id: String, lifetime: UUID) {
        guard let window = prompts[id], window.lifetime == lifetime else { return }
        prompts[id] = nil
        window.discard()
    }
}

/// One nonmodal question. It never takes focus from the app in front: the agent is never
/// the active app, so the window is a floating, non-activating panel that still takes clicks.
@MainActor
final class FollowPromptWindow: NSObject, NSWindowDelegate {
    let lifetime: UUID
    let panel: NSPanel
    private let answered: (Bool) -> Void
    private var closing = false

    init(prompt: FollowPrompt, name: String, lifetime: UUID, answered: @escaping (Bool) -> Void) {
        self.lifetime = lifetime; self.answered = answered
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
                        styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        let opening = prompt.kind == "open"
        panel.title = opening ? "Open a link?" : "Allow clipboard follow?"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        let text = NSTextField(wrappingLabelWithString: opening
            ? "Open this link from \(name)?\n\(prompt.url ?? "")"
            : "Allow \(name) to replace this Mac’s clipboard?")
        text.widthAnchor.constraint(equalToConstant: 380).isActive = true
        let refuse = NSButton(title: "Not now", target: self, action: #selector(refusePressed))
        let allow = NSButton(title: opening ? "Open" : "Allow", target: self, action: #selector(allowPressed))
        allow.keyEquivalent = "\r"
        let buttons = NSStackView(views: [refuse, allow])
        buttons.spacing = 8
        let stack = NSStackView(views: [text, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        panel.contentView = stack
    }

    func present() {
        panel.center()
        panel.orderFrontRegardless()
    }

    /// Closes the window without answering. Safe to call more than once.
    func discard() {
        guard !closing else { return }
        closing = true
        panel.close()
    }

    @objc private func allowPressed() { answered(true) }
    @objc private func refusePressed() { answered(false) }

    /// The close button refuses, as "Not now" does.
    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        answered(false)
    }
}
#endif
