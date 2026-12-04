#if DEBUG
import CatflapCore
import Foundation

/// Headless integration double, enabled only explicitly with the ordinary desktop off.
/// It simulates the watcher seeing the exact origin-marked offer, never a system clipboard.
actor TestFollowPlatform: FollowPlatform {
    // No native resources; synthetic queued work is explicitly owned/drained by the fixture.
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
    let history: ClipboardHistory
    private var writes = 0
    private var opens = 0
    private var lastURL: String?
    private var offer: (ClipboardContent, ClipboardOrigin)?
    init(history: ClipboardHistory) { self.history = history }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult {
        // This is the synthetic native publication; watcher observation is downstream.
        let result = lease.commit { offer = (content, origin); writes += 1 }
        guard result == .committed else { return result }
        _ = try await history.ingest(offeredTypes: [ClipboardOrigin.linuxType], origin: origin) { content }
        return result
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult { lease.commit {} }
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult {
        lease.commit { opens += 1; lastURL = url.absoluteString }
    }
    struct State: Encodable { let writes: Int; let opens: Int; let last_url: String? }
    func state() -> State { State(writes: writes, opens: opens, last_url: lastURL) }
}
#endif
