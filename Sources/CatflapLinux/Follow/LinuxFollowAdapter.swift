import CGtk
import CAdwaita
import CatflapCore
import Foundation

/// One production adapter for the agent's GTK lifetime, independent of panel visibility.
final class LinuxFollowAdapter: FollowPlatform, @unchecked Sendable {
    let loop: GtkLoop
    let tasks: FollowEffectTasks
    let prompts: FollowPromptController
    private let runtime: AgentRuntime
    private let publisher: LinuxClipboardPublisher
    // GTK thread only. Lifetime IDs, not adapter identity, scope retirement.
    private var retired: Set<UUID> = []
    private var launches: [UUID: NativeURIRequest] = [:]
    private var waiters: [UUID: [FollowCompletion]] = [:]
    init(loop: GtkLoop, follow: FollowService, runtime: AgentRuntime, tasks: FollowEffectTasks, publisher: LinuxClipboardPublisher) {
        self.loop = loop; self.runtime = runtime; self.tasks = tasks; self.publisher = publisher
        prompts = FollowPromptController(follow: follow, tasks: tasks)
    }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        let offer = try LinuxClipboardOffer(content, origin: origin)
        let result = await loop.perform { [self] in
            Result<FollowEffectResult, Error> {
                guard !retired.contains(lease.lifetimeID) else { return .rejected }
                return try publisher.publish(offer, lease: lease)
            }
        }
        return try result?.get() ?? .rejected
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        let response = await runtime.handle(ControlRequest("devices"))
        let name = (try? response.decode([DeviceSummary].self))?.first { $0.id == prompt.deviceID }?.name ?? "the paired device"
        return await loop.perform { [self] in
            guard !retired.contains(lease.lifetimeID) else { return FollowEffectResult.rejected }
            return prompts.present(prompt, name: name, lease: lease)
        } ?? .rejected
    }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult {
        guard let normalized = LinkNormalizer.normalize(url.absoluteString), normalized == url else { throw LinuxFollowFailure.failed }
        let request = await loop.perform { [self] () -> NativeURIRequest? in
            guard !retired.contains(lease.lifetimeID) else { return nil }
            let id = UUID()
            let request = NativeURIRequest(url: normalized, lifetime: lease.lifetimeID) { [weak self] in
                guard let self else { return }
                launches[id] = nil
                finishRetirement(lease.lifetimeID)
            }
            launches[id] = request
            request.submit(lease: lease)
            return request
        }
        guard let request = request ?? nil else { return .rejected }
        return try await request.value()
    }
    func withdrawPrompt(id: String, lifetime: UUID) async {
        await loop.perform { [self] in prompts.withdraw(id: id, lifetime: lifetime) }
    }
    func retire(lifetime: UUID) async {
        await loop.perform { [self] in
            retired.insert(lifetime)
            publisher.retire(lifetime)
            prompts.retire(lifetime)
            for request in launches.values where request.lifetime == lifetime { request.cancel() }
        }
        // Joining answer/local tasks happens off GTK. They may still need its context.
        await tasks.retire(lifetime)
        let completion = await loop.perform { [self] in
            let completion = FollowCompletion()
            if launches.values.contains(where: { $0.lifetime == lifetime }) { waiters[lifetime, default: []].append(completion) }
            else { completion.finish() }
            return completion
        }
        await completion?.wait()
    }
    private func finishRetirement(_ lifetime: UUID) {
        guard !launches.values.contains(where: { $0.lifetime == lifetime }) else { return }
        for waiter in waiters.removeValue(forKey: lifetime) ?? [] { waiter.finish() }
    }
}

/// Owns the typed GTK submission and its completion. Cancellation can prevent future work,
/// but an already submitted URL is never claimed undone or browser-visible.
private final class NativeURIRequest: @unchecked Sendable {
    let lifetime: UUID
    private let launcher: OpaquePointer
    private let cancellable: UnsafeMutablePointer<GCancellable>
    private let completed: () -> Void
    private let lock = NSLock()
    private var result: Result<FollowEffectResult, Error>?
    private var continuation: CheckedContinuation<FollowEffectResult, Error>?
    init(url: URL, lifetime: UUID, completed: @escaping () -> Void) {
        self.lifetime = lifetime; self.completed = completed
        launcher = gtk_uri_launcher_new(url.absoluteString)!
        cancellable = g_cancellable_new()!
    }
    func submit(lease: FollowEffectLease) {
        let result = lease.commit {
            // This call itself submits the typed URI. There is no delayed shell/process hop.
            gtk_uri_launcher_launch(launcher, nil, cancellable, { source, result, data in
                guard let data else { return }
                let request = Unmanaged<NativeURIRequest>.fromOpaque(data).takeRetainedValue()
                var error: UnsafeMutablePointer<GError>?
                let ok = gtk_uri_launcher_launch_finish(OpaquePointer(source), result, &error)
                if let error { g_error_free(error) }
                request.finish(ok != 0 ? .success(.committed) : .failure(LinuxFollowFailure.partialOrUncertain))
            }, Unmanaged.passRetained(self).toOpaque())
        }
        if result == .rejected { finish(.success(.rejected)) }
    }
    func cancel() { g_cancellable_cancel(cancellable) }
    private func finish(_ value: Result<FollowEffectResult, Error>) {
        let waiter = lock.withLock { result = value; defer { continuation = nil }; return continuation }
        waiter?.resume(with: value)
        g_object_unref(UnsafeMutableRawPointer(launcher)); g_object_unref(UnsafeMutableRawPointer(cancellable))
        completed()
    }
    func value() async throws -> FollowEffectResult {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if let result { continuation.resume(with: result) }
                else { self.continuation = continuation }
            }
        }
    }
}
