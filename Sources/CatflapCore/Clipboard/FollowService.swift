import Foundation

/// Origin metadata is for loop prevention, never permission. Keep it on the same clipboard
/// offer as the content. Unknown/malformed markers must also suppress onward follow.
public struct ClipboardOrigin: Codable, Sendable {
    public static let macType = "org.catflap.clipboard-origin"
    public static let linuxType = "application/x-catflap-clipboard-origin"
    public let deviceID: String
    public let keep: Bool
    public init(deviceID: String, keep: Bool) { self.deviceID = deviceID; self.keep = keep }
    enum CodingKeys: String, CodingKey { case deviceID = "device_id", keep }
}
public enum FollowPermission: String, Codable, Sendable { case unset, allowed, refused }
public enum LinkOpenPolicy: String, Codable, Sendable { case ask, always }
public struct FollowPrompt: Codable, Sendable {
    public let id: String
    public let deviceID: String
    public let kind: String
    public let expiresAt: Date
    public let url: String?
    enum CodingKeys: String, CodingKey { case id, kind, url, deviceID = "device_id", expiresAt = "expires_at" }
}
/// Implemented by the desktop adapter. Prompt delivery must return without waiting for an
/// answer; answer through FollowService.answer or its control command. Core owns validation.
public protocol FollowPlatform: Sendable {
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) async throws -> FollowEffectResult
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult
    func openURL(_ url: URL, lease: FollowEffectLease) async throws -> FollowEffectResult
    /// Remove only this question in this lifetime; never a replacement's widgets.
    func withdrawPrompt(id: String, lifetime: UUID) async
    /// Fence adapter admission and drain owned callbacks/widgets for exactly this lifetime.
    func retire(lifetime: UUID) async
}
public enum LinkNormalizer {
    public static func normalize(_ input: String) -> URL? {
        // Shell copies commonly include one terminating LF, never embedded whitespace.
        let text = input.hasSuffix("\n") ? String(input.dropLast()) : input
        guard !text.isEmpty, text.utf8.count <= 8192,
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              !text.contains("\\"), let decoded = text.removingPercentEncoding,
              !decoded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        if let port = parts.port, !(1...65535).contains(port) { return nil }
        parts.scheme = scheme; parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        guard let url = parts.url, url.host != nil else { return nil }
        return url
    }
}

public actor FollowService {
    private struct Pending {
        let prompt: FollowPrompt
        let content: ClipboardContent
        let keep: Bool
        let transferID: String
        let arrival: UUID
        let sequence: UInt64
        var presentation: String
    }
    private let store: Store
    private let transfers: TransferService
    private let clock: any TransferClock
    private let sleeper: any TransferSleeper
    private var platform: (any FollowPlatform)?
    private var pending: [String: Pending] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    // Optional fixture ownership: capture synchronously, before take/stop can lose a handle.
    private var timerTaskCaptureForTesting: (@Sendable (Task<Void, Never>) -> Void)?
    func setTimerTaskCaptureForTesting(_ capture: (@Sendable (Task<Void, Never>) -> Void)?) {
        timerTaskCaptureForTesting = capture
    }
    private var prompted: Set<String> = []
    private var answering: Set<String> = []
    private var lifetime = UUID()
    private var stopped = false
    private var permissionRevisions: [String: UUID] = [:]
    private var permissionUpdates: [String: Task<Void, any Error>] = [:]
    private var latestArrivals: [String: UUID] = [:]
    private var ownedTimers: [UUID: Task<Void, Never>] = [:]
    private var timerDevices: [UUID: String] = [:]
    private var retirementDevices: [UUID: String] = [:]
    private var targetChanges: [UUID: (String?, Task<Void, any Error>)] = [:]
    private var retirements: [UUID: Task<Void, Never>] = [:]
    private let effects = FollowEffectAuthority()
    private var openRevisions: [String: UUID] = [:]
    private var openUpdates: [String: Task<Void, any Error>] = [:]
    private var latestOpenArrivals: [String: UUID] = [:]
    // Inert unless a test explicitly controls the retention suspension boundary.
    private var beforeRetainForTesting: (@Sendable () async -> Void)?
    func setBeforeRetainForTesting(_ hook: (@Sendable () async -> Void)?) { beforeRetainForTesting = hook }
    // Internal, inert scheduling observations; the real Store still performs every read/write.
    enum ProofPoint: Equatable, Sendable {
        case permissionAdmitted(FollowPermission), permissionWriteWillStart(FollowPermission)
        case permissionWriteDidFinish(FollowPermission), permissionReadWillWait, permissionReadDidLoad
        case openPolicyDidLoad, openPolicyReadWillWait
        case openPolicyAdmitted(LinkOpenPolicy), openPolicyWriteWillStart(LinkOpenPolicy), openPolicyWriteDidFinish(LinkOpenPolicy)
        case deviceDrainWillJoin(String), deviceTimerDidJoin(String), deviceWithdrawalDidJoin(String)
    }
    private var proofHook: (@Sendable (ProofPoint) async -> Void)?
    func setProofHookForTesting(_ hook: (@Sendable (ProofPoint) async -> Void)?) { proofHook = hook }
    func pendingCountForTesting() -> Int { pending.count } // Does not call expire().
    func timerTasksForTesting() -> [Task<Void, Never>] { Array(timers.values) }
    public init(store: Store, transfers: TransferService, clock: any TransferClock = SystemTransferClock(), sleeper: any TransferSleeper = SystemTransferSleeper()) {
        self.store = store; self.transfers = transfers; self.clock = clock; self.sleeper = sleeper
        effects.set(.lifetime, lifetime.uuidString)
    }
    /// Admit explicit local Copy synchronously, before fetching or preparing content.
    public nonisolated func admitLocalCopy() -> FollowEffectLease { effects.localCopy(clock: clock) }
    nonisolated func fenceDevice(_ id: String) { effects.revokeDevice(id) }
    nonisolated func pairedDevice(_ id: String) { effects.pairDevice(id) }
    /// Called after the synchronous effect fence, before deleting persistent pairing state.
    func drainDevice(_ id: String) async {
        let permissionRevision = UUID(), openRevision = UUID()
        permissionRevisions[id] = permissionRevision; openRevisions[id] = openRevision
        effects.set(.permission(id), permissionRevision.uuidString)
        effects.set(.openPolicy(id), openRevision.uuidString)
        latestArrivals[id] = nil; latestOpenArrivals[id] = nil
        effects.set(.arrival(id), nil); effects.set(.openArrival(id), nil)
        _ = take("follow/" + id); _ = take("open/" + id)
        prompted.remove(id)
        let timers = ownedTimers.filter { timerDevices[$0.key] == id }.map(\.value)
        let withdrawals = retirements.filter { retirementDevices[$0.key] == id }.map(\.value)
        let permission = permissionUpdates[id], policy = openUpdates[id]
        let targets = targetChanges.values.filter { $0.0 == id }.map { $0.1 }
        for task in timers { task.cancel() }
        if let proofHook { await proofHook(.deviceDrainWillJoin(id)) }
        for task in timers {
            await task.value
            if let proofHook { await proofHook(.deviceTimerDidJoin(id)) }
        }
        for task in withdrawals {
            await task.value
            if let proofHook { await proofHook(.deviceWithdrawalDidJoin(id)) }
        }
        if let permission { _ = await permission.result }
        if let policy { _ = await policy.result }
        for task in targets { _ = await task.result }
        if permissionRevisions[id] == permissionRevision { permissionUpdates[id] = nil }
        if openRevisions[id] == openRevision { openUpdates[id] = nil }
    }
    public func setPlatform(_ platform: (any FollowPlatform)?) async {
        guard !stopped else { return }
        let oldPlatform = self.platform, oldLifetime = lifetime
        lifetime = UUID()
        effects.set(.lifetime, lifetime.uuidString)
        effects.set(.localAdmission, platform == nil ? nil : "enabled")
        let attachedLifetime = lifetime
        self.platform = platform
        if let oldPlatform {
            let retirement = retire(oldPlatform, lifetime: oldLifetime)
            await retirement.value
        }
        guard lifetime == attachedLifetime, !stopped else { return }
        if let platform {
            for key in Array(pending.keys) {
                guard lifetime == attachedLifetime, !stopped else { return }
                // A prior callback may have replaced or removed another pending item.
                guard var item = pending[key], item.prompt.expiresAt > clock.now() else { continue }
                // Failed permission writes revoke presentation authority without removing
                // the question. Reissue it, never revive an old generation or lease.
                item.presentation = UUID().uuidString
                let alreadyPresented = effects.replacePrompt(key, generation: item.presentation,
                    preservingPresentation: true)
                pending[key] = item
                if !alreadyPresented {
                    await present(item.prompt, generation: item.presentation, on: platform, lifetime: attachedLifetime)
                }
            }
        }
    }
    public func stop() {
        guard !stopped else { return }
        let oldPlatform = platform, oldLifetime = lifetime
        stopped = true; lifetime = UUID()
        effects.set(.lifetime, lifetime.uuidString)
        effects.set(.localAdmission, nil)
        for task in ownedTimers.values { task.cancel() }
        timers = [:]; pending = [:]; platform = nil
        if let oldPlatform { _ = retire(oldPlatform, lifetime: oldLifetime) }
    }
    /// Stop is the admission fence; drain is the owned completion barrier before GTK teardown.
    public func drain() async {
        stop()
        for task in Array(ownedTimers.values) { await task.value }
        for task in Array(retirements.values) { await task.value }
        for task in Array(permissionUpdates.values) { _ = await task.result }
        for task in Array(openUpdates.values) { _ = await task.result }
    }
    private func retire(_ adapter: any FollowPlatform, lifetime: UUID) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { await adapter.retire(lifetime: lifetime); self.retirementFinished(id) }
        retirements[id] = task
        return task
    }
    private func retirementFinished(_ id: UUID) { retirements[id] = nil; retirementDevices[id] = nil }
    private func timerFinished(_ id: UUID) { ownedTimers[id] = nil; timerDevices[id] = nil }
    private func withdraw(_ prompt: FollowPrompt) {
        guard let platform else { return }
        let id = UUID(), lifetime = lifetime
        let task = Task { await platform.withdrawPrompt(id: prompt.id, lifetime: lifetime); self.retirementFinished(id) }
        retirements[id] = task
        retirementDevices[id] = prompt.deviceID
    }
    private var lastFailure: String?
    func transfersForInstallation() -> TransferService { transfers }
    public func noteFailure(_ error: any Error) {
        // Only fixed messages: errors from platform implementations may contain content.
        lastFailure = error is ClipboardFailure ? "Invalid clipboard content." : "The desktop action could not be completed."
    }
    func requirePaired(_ deviceID: String) async throws {
        guard try await store.devices().contains(where: { $0.id == deviceID }) else { throw TransferFailure.unknownDevice }
    }
    public func settings(deviceID: String? = nil) async throws -> FollowSettings {
        if let deviceID { try await requirePaired(deviceID) }
        return try await FollowSettings(target: target(), deviceID: deviceID,
            permission: deviceID == nil ? nil : permission(deviceID: deviceID!),
            openPolicy: deviceID == nil ? nil : openPolicy(deviceID: deviceID!), lastFailure: lastFailure)
    }
    public func target() async throws -> String? { try await store.setting("clipboard.follow_to").flatMap { $0.isEmpty ? nil : $0 } }
    public func setTarget(_ deviceID: String?) async throws {
        let epoch = deviceID.flatMap { effects.deviceEpoch($0) }
        if let deviceID, !effects.deviceIsCurrent(deviceID, epoch: epoch) { throw TransferFailure.unknownDevice }
        let id = UUID(), store = store
        let task = Task {
            try await store.transaction { sql in
                if let deviceID {
                    guard !(try sql.query("SELECT id FROM devices WHERE id=?", bindings: [.text(deviceID)])).isEmpty else { throw TransferFailure.unknownDevice }
                }
                try sql.execute("INSERT INTO settings(key,value) VALUES('clipboard.follow_to',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", bindings: [.text(deviceID ?? "")])
            }
        }
        targetChanges[id] = (deviceID, task)
        defer { targetChanges[id] = nil }
        try await task.value
    }
    public func permission(deviceID: String) async throws -> FollowPermission {
        try await readPermission(deviceID: deviceID).value
    }
    private func readPermission(deviceID: String) async throws -> (value: FollowPermission, revision: UUID?) {
        while true {
            let revision = permissionRevisions[deviceID]
            // A receive must not observe the old stored grant under a new revision while
            // that revision's settings write is still in flight.
            if let proofHook { await proofHook(.permissionReadWillWait) }
            if let update = permissionUpdates[deviceID] { try await update.value }
            let value = FollowPermission(rawValue: try await store.setting("clipboard.follow_permission." + deviceID) ?? "") ?? .unset
            if let proofHook { await proofHook(.permissionReadDidLoad) }
            if permissionRevisions[deviceID] == revision { return (value, revision) }
        }
    }
    /// `consent` is the device's consent epoch captured when the work was admitted, so an
    /// unpair and re-pair while it was suspended fails this check on its own.
    private func isCurrent(deviceID: String, revision: UUID?, lifetime: UUID, consent: String?) -> Bool {
        !stopped && self.lifetime == lifetime && permissionRevisions[deviceID] == revision
            && effects.deviceIsCurrent(deviceID, epoch: consent)
    }
    public func openPolicy(deviceID: String) async throws -> LinkOpenPolicy {
        try await readOpenPolicy(deviceID: deviceID).value
    }
    private func readOpenPolicy(deviceID: String) async throws -> (value: LinkOpenPolicy, revision: UUID?) {
        while true {
            let revision = openRevisions[deviceID]
            if let proofHook { await proofHook(.openPolicyReadWillWait) }
            if let update = openUpdates[deviceID] { try await update.value }
            let value = LinkOpenPolicy(rawValue: try await store.setting("links.open_policy." + deviceID) ?? "") ?? .ask
            if let proofHook { await proofHook(.openPolicyDidLoad) }
            if openRevisions[deviceID] == revision { return (value, revision) }
        }
    }
    public func setPermission(_ value: FollowPermission, deviceID: String) async throws {
        try await changePermission(value, deviceID: deviceID)
    }
    private func changePermission(_ value: FollowPermission, deviceID: String, retained: Pending? = nil) async throws {
        guard !stopped else { return }
        let consent = effects.deviceEpoch(deviceID)
        guard effects.deviceIsCurrent(deviceID, epoch: consent) else { throw TransferFailure.unknownDevice }
        let lifetime = lifetime, revision = UUID()
        permissionRevisions[deviceID] = revision
        // Fence dispatched work before any Store or proof-hook suspension.
        effects.set(.permission(deviceID), revision.uuidString)
        effects.invalidatePrompt("follow/" + deviceID)
        // Serialize persisted changes in their actor admission order. Actor hops to Store
        // are not FIFO; a late older write must not restore a revoked grant in SQLite.
        let previous = permissionUpdates[deviceID], store = store, proofHook = proofHook, effects = effects
        let update = Task {
            if let previous { _ = await previous.result } // Failed predecessors do not block a new explicit choice.
            if let proofHook { await proofHook(.permissionWriteWillStart(value)) }
            guard effects.deviceIsCurrent(deviceID, epoch: consent) else { return }
            try await store.setSetting("clipboard.follow_permission." + deviceID, value: value.rawValue)
            if let proofHook { await proofHook(.permissionWriteDidFinish(value)) }
        }
        permissionUpdates[deviceID] = update
        if let proofHook { await proofHook(.permissionAdmitted(value)) }
        defer { if permissionRevisions[deviceID] == revision { permissionUpdates[deviceID] = nil } }
        try await update.value
        guard isCurrent(deviceID: deviceID, revision: revision, lifetime: lifetime, consent: consent) else { return }
        let key = "follow/" + deviceID
        // Reset is an explicit invitation to ask again, even after an earlier refusal or
        // expired question. Existing held content is not written by this transition.
        if value == .unset { prompted.remove(deviceID) }
        if value != .unset {
            // An answer may have retained an older item while a new one became pending.
            // Drain that newest item OR the retained fallback, never both clipboard writes.
            let held = take(key)
            guard let item = held ?? retained, item.prompt.expiresAt > clock.now() else { return }
            if value == .allowed { effects.eligible(item.sequence) }
            // An answer retained its own item already; retain only a newer held one.
            if let held, held.arrival != retained?.arrival { try await retain(held) }
            if value == .allowed {
                try await write(item.content, deviceID: deviceID, keep: item.keep, revision: revision,
                                lifetime: lifetime, consent: consent, arrival: item.arrival, sequence: item.sequence)
            }
        }
    }
    public func setOpenPolicy(_ value: LinkOpenPolicy, deviceID: String) async throws {
        guard !stopped else { return }
        let consent = effects.deviceEpoch(deviceID)
        guard effects.deviceIsCurrent(deviceID, epoch: consent) else { throw TransferFailure.unknownDevice }
        let revision = UUID()
        openRevisions[deviceID] = revision
        effects.set(.openPolicy(deviceID), revision.uuidString)
        let previous = openUpdates[deviceID], store = store, proofHook = proofHook, effects = effects
        let update = Task {
            if let previous { _ = await previous.result }
            if let proofHook { await proofHook(.openPolicyWriteWillStart(value)) }
            guard effects.deviceIsCurrent(deviceID, epoch: consent) else { return }
            try await store.setSetting("links.open_policy." + deviceID, value: value.rawValue)
            if let proofHook { await proofHook(.openPolicyWriteDidFinish(value)) }
        }
        openUpdates[deviceID] = update
        if let proofHook { await proofHook(.openPolicyAdmitted(value)) }
        defer { if openRevisions[deviceID] == revision { openUpdates[deviceID] = nil } }
        try await update.value
    }
    public func prompts() -> [FollowPrompt] {
        expire()
        return pending.values.map(\.prompt).sorted { $0.id < $1.id }
    }
    public func answer(id: String, allow: Bool) async throws {
        expire()
        guard let key = pending.first(where: { $0.value.prompt.id == id })?.key, let held = pending[key],
              !answering.contains(id) else { throw ClipboardFailure.missing }
        if held.prompt.kind == "follow" {
            // The question stays pending until the answer is applied: a Store failure or a
            // fence while retaining leaves it to be answered again, not silently lost.
            // changePermission takes it (or a newer held item) once the permission is stored.
            answering.insert(id)
            defer { answering.remove(id) }
            let deviceID = held.prompt.deviceID
            let revision = permissionRevisions[deviceID], lifetime = lifetime, consent = effects.deviceEpoch(deviceID)
            try await retain(held)
            guard isCurrent(deviceID: deviceID, revision: revision, lifetime: lifetime, consent: consent) else {
                throw ClipboardFailure.answerSuperseded
            }
            try await changePermission(allow ? .allowed : .refused, deviceID: deviceID, retained: held)
            return
        }
        guard let item = take(key) else { throw ClipboardFailure.missing }
        if allow, let text = String(data: item.content.data, encoding: .utf8), let url = LinkNormalizer.normalize(text) {
            guard let platform else { throw AgentError.unsupported }
            // This answer is a new explicit one-shot authorization. Capture its epoch
            // now, without a Store hop that could relabel it after a later policy change.
            let lease = openLease(deviceID: item.prompt.deviceID, revision: openRevisions[item.prompt.deviceID],
                                  arrival: item.arrival, lifetime: lifetime, deadline: item.prompt.expiresAt)
            _ = try await platform.openURL(url, lease: lease)
        }
    }
    private func take(_ key: String) -> Pending? {
        effects.set(.prompt(key), nil)
        timers.removeValue(forKey: key)?.cancel()
        let item = pending.removeValue(forKey: key)
        if let item { withdraw(item.prompt) }
        return item
    }
    public func expire() {
        let expired = pending.filter { $0.value.prompt.expiresAt <= clock.now() }.map(\.key)
        for key in expired { _ = take(key) }
    }
    private func hold(deviceID: String, id: String, kind: String, content: ClipboardContent, keep: Bool,
                      arrival: UUID, sequence: UInt64 = 0) async {
        expire()
        let key = kind + "/" + deviceID
        // At most one item per sender/intent and 32 total, all memory-only.
        guard pending[key] != nil || pending.count < 32 else { return }
        let previous = pending[key]
        timers.removeValue(forKey: key)?.cancel()
        let newPrompt = FollowPrompt(id: UUID().uuidString, deviceID: deviceID, kind: kind, expiresAt: clock.now().addingTimeInterval(600), url: kind == "open" ? String(data: content.data, encoding: .utf8) : nil)
        let prompt = kind == "follow" ? (previous?.prompt ?? newPrompt) : newPrompt
        if let previous, previous.prompt.id != prompt.id { withdraw(previous.prompt) }
        let presentation = UUID().uuidString
        let alreadyPresented = effects.replacePrompt(key, generation: presentation,
            preservingPresentation: kind == "follow" && previous != nil)
        pending[key] = Pending(prompt: prompt, content: content, keep: keep, transferID: id,
                               arrival: arrival, sequence: sequence, presentation: presentation)
        let sleeper = sleeper
        let remaining = max(0, prompt.expiresAt.timeIntervalSince(clock.now()))
        let timerID = UUID()
        let timer = Task { [weak self] in
            await sleeper.sleep(seconds: remaining)
            if !Task.isCancelled { await self?.expire() }
            await self?.timerFinished(timerID)
        }
        ownedTimers[timerID] = timer
        timerDevices[timerID] = deviceID
        timerTaskCaptureForTesting?(timer)
        timers[key] = timer
        // Follow asks once per sender until answered/restarted. Explicit Open actions each ask.
        let needsPresentation = kind == "open" || (previous != nil ? !alreadyPresented : prompted.insert(deviceID).inserted)
        if needsPresentation, let platform {
            await present(prompt, generation: presentation, on: platform, lifetime: lifetime)
        }
    }
    private func present(_ prompt: FollowPrompt, generation: String, on platform: any FollowPlatform, lifetime: UUID) async {
        let lease = effects.lease(lifetime: lifetime,
            stamps: [(.prompt(prompt.kind + "/" + prompt.deviceID), generation)],
            deadline: prompt.expiresAt, clock: clock)
        _ = await platform.requestPermission(prompt, lease: lease)
    }
    private func openLease(deviceID: String, revision: UUID?, arrival: UUID, lifetime: UUID,
                           deadline: Date? = nil) -> FollowEffectLease {
        effects.lease(lifetime: lifetime, stamps: [(.openPolicy(deviceID), revision?.uuidString),
            (.openArrival(deviceID), arrival.uuidString)], deadline: deadline, clock: clock)
    }
    private func retain(_ item: Pending) async throws {
        try await retain(deviceID: item.prompt.deviceID, id: item.transferID, content: item.content)
    }
    private func retain(deviceID: String, id: String, content: ClipboardContent) async throws {
        if let beforeRetainForTesting { await beforeRetainForTesting() }
        try await transfers.retainFollowed(deviceID: deviceID, id: id, content: content)
    }
    private func write(_ content: ClipboardContent, deviceID: String, keep: Bool, revision: UUID?,
                       lifetime: UUID, consent: String?, arrival: UUID, sequence: UInt64) async throws {
        guard isCurrent(deviceID: deviceID, revision: revision, lifetime: lifetime, consent: consent),
              latestArrivals[deviceID] == arrival else { return }
        guard let platform else { throw AgentError.unsupported }
        let lease = effects.lease(lifetime: lifetime, stamps: [(.permission(deviceID), revision?.uuidString),
            (.arrival(deviceID), arrival.uuidString)], sequence: sequence, clock: clock)
        _ = try await platform.writeClipboard(content, origin: ClipboardOrigin(deviceID: deviceID, keep: keep), lease: lease)
    }
    public func received(deviceID: String, id: String, content: ClipboardContent, keep: Bool, intent: String) async throws {
        guard !stopped else { return }
        let consent = effects.deviceEpoch(deviceID)
        guard effects.deviceIsCurrent(deviceID, epoch: consent) else { return }
        let lifetime = lifetime
        if intent == "follow" {
            let sequence = effects.nextSequence()
            let arrival = UUID()
            latestArrivals[deviceID] = arrival
            effects.set(.arrival(deviceID), arrival.uuidString)
            let permission = try await readPermission(deviceID: deviceID)
            guard self.lifetime == lifetime, !stopped, effects.deviceIsCurrent(deviceID, epoch: consent) else { return }
            switch permission.value {
            case .unset:
                guard latestArrivals[deviceID] == arrival else { return }
                await hold(deviceID: deviceID, id: id, kind: "follow", content: content, keep: keep, arrival: arrival, sequence: sequence)
            case .allowed:
                // Reserve original ingress order BEFORE retention/native preparation.
                // Refused/unset arrivals never advance this global eligible watermark.
                effects.eligible(sequence)
                try await retain(deviceID: deviceID, id: id, content: content)
                try await write(content, deviceID: deviceID, keep: keep, revision: permission.revision,
                                lifetime: lifetime, consent: consent, arrival: arrival, sequence: sequence)
            case .refused:
                try await retain(deviceID: deviceID, id: id, content: content)
            }
        } else if intent == "open" {
            guard let text = String(data: content.data, encoding: .utf8), let url = LinkNormalizer.normalize(text) else { throw ClipboardFailure.invalid }
            let arrival = UUID()
            latestOpenArrivals[deviceID] = arrival
            effects.set(.openArrival(deviceID), arrival.uuidString)
            _ = take("open/" + deviceID)
            let policy = try await readOpenPolicy(deviceID: deviceID)
            guard self.lifetime == lifetime, !stopped, latestOpenArrivals[deviceID] == arrival,
                  effects.deviceIsCurrent(deviceID, epoch: consent) else { return }
            if policy.value == .always {
                guard let platform else { throw AgentError.unsupported }
                let lease = openLease(deviceID: deviceID, revision: policy.revision, arrival: arrival, lifetime: lifetime)
                _ = try await platform.openURL(url, lease: lease)
            } else {
                await hold(deviceID: deviceID, id: id, kind: "open", content: .text(url.absoluteString), keep: keep,
                           arrival: arrival)
            }
        }
    }
    /// Called only after capture's gates and commit; marked origins never call this.
    /// A target being unpaired, or left fenced by a failed removal, is not sent to.
    public func recorded(id: String, content: ClipboardContent, keep: Bool, clipboard: ClipboardService) async throws {
        guard let target = try await target(), content.kind != .files, !effects.deviceIsRevoked(target) else { return }
        let payload = try await clipboard.payload(forItem: id, keep: keep)
        guard !effects.deviceIsRevoked(target) else { return }
        _ = try await transfers.send(.init(deviceIDs: [target], payloads: [payload], keep: keep, wait: false, intent: "follow", clipKind: content.kind.rawValue))
    }
    public func open(deviceID: String, id: String) async throws {
        guard let row = try await transfers.status(deviceID: deviceID, id: id), row.direction == "received", row.status == "ok",
              let text = try await transfers.copyText(deviceID: deviceID, id: id), LinkNormalizer.normalize(text) != nil else { throw ClipboardFailure.invalid }
        try await received(deviceID: deviceID, id: id, content: .text(text), keep: row.keep, intent: "open")
    }
}
