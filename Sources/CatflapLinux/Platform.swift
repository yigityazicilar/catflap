import CatflapCore
import Foundation

/// The desktop lifetime belongs to the agent, never to whether its panel is visible.
public actor Platform {
    private var clipboard: (any ClipboardWatcher)?
    private var desktop: Task<LinuxDesktop?, Never>?
    public static func start(on runtime: AgentRuntime) async throws -> Platform {
        let platform = Platform()
        await platform.install(on: runtime)
        return platform
    }
    private func install(on runtime: AgentRuntime) async {
        if let history = await runtime.service(ClipboardHistory.self) {
            let watcher = DesktopBackends.clipboardWatcher(history: history, runtime: runtime)
            clipboard = watcher
            await watcher.start()
        } else { await runtime.updatePlatformStatus { $0.clipboardCapture = "failed" } }
        desktop = Task {
            guard DesktopSession.hasPanelDisplay(ProcessInfo.processInfo.environment),
                  let follow = await runtime.service(FollowService.self),
                  let loop = await GtkLoop.start() else { return nil }
            // A lost publisher connection is reported, never overwritten by the opening state.
            let lost: @Sendable () -> Void = { Task { await runtime.updatePlatformStatus { $0.clipboardPublish = "failed" } } }
            guard let opened = await loop.perform({ () -> (LinuxClipboardPublisher, String) in
                let publisher = LinuxClipboardPublisher(loop: loop, onFailure: lost)
                return (publisher, publisher.status)
            }) else {
                await loop.stop(); return nil
            }
            let (publisher, state) = opened
            await runtime.updatePlatformStatus { if $0.clipboardPublish != "failed" { $0.clipboardPublish = state } }
            let tasks = FollowEffectTasks()
            let writer = ClipboardWriter(follow: follow, runtime: runtime, loop: loop, tasks: tasks, publisher: publisher)
            let adapter = LinuxFollowAdapter(loop: loop, follow: follow, runtime: runtime, tasks: tasks, publisher: publisher)
            await follow.setPlatform(adapter)
            let panel = Task.isCancelled ? nil : await PanelController.start(on: runtime, loop: loop, clipboard: writer)
            return LinuxDesktop(loop: loop, follow: follow, adapter: adapter, writer: writer, publisher: publisher, panel: panel)
        }
    }
    /// Bounded: GTK's start can sit in a portal call and a native effect can stall, and the
    /// agent must still stop within seconds. Past the limit the desktop is left to process exit.
    public func stop(limit: Duration = .seconds(6)) async {
        let task = desktop; desktop = nil
        task?.cancel()
        if let task {
            let finished = await Self.run(within: limit) {
                guard let desktop = await task.value else { return }
                await desktop.follow.drain()
                await desktop.panel?.stop()
                await desktop.loop.perform { desktop.publisher.close() }
                await desktop.loop.stop(limit: .seconds(3))
            }
            if !finished { FileHandle.standardError.write(Data("catflap: the desktop did not stop within \(limit); exiting without it\n".utf8)) }
        }
        let watcher = clipboard; clipboard = nil
        await watcher?.stop()
    }
    /// True when `body` finished within `limit`; otherwise it keeps running unawaited.
    static func run(within limit: Duration, _ body: @escaping @Sendable () async -> Void) async -> Bool {
        let once = StopOnce()
        return await withCheckedContinuation { (result: CheckedContinuation<Bool, Never>) in
            Task { await body(); if once.claim() { result.resume(returning: true) } }
            Task { try? await Task.sleep(for: limit); if once.claim() { result.resume(returning: false) } }
        }
    }
}
private final class StopOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    /// True for the first caller only.
    func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
}
private struct LinuxDesktop: Sendable {
    let loop: GtkLoop
    let follow: FollowService
    let adapter: LinuxFollowAdapter
    let writer: ClipboardWriter
    let publisher: LinuxClipboardPublisher
    let panel: PanelController?
}
