import Foundation
import Testing
@testable import CatflapCore

/// Shared synthetic-only proof fixtures. Only the desktop effect is replaced.
actor FollowProofPlatform: FollowPlatform {
    // No native resources; synthetic queued work is explicitly owned/drained by the fixture.
    func withdrawPrompt(id: String, lifetime: UUID) async {}
    func retire(lifetime: UUID) async {}
    struct Write: Sendable { let content: ClipboardContent; let origin: ClipboardOrigin }
    var writes: [Write] = []
    var prompts: [FollowPrompt] = []
    var opens: [URL] = []
    var promptGate: FollowProofLatch?
    var failWrite = false
    func configure(promptGate: FollowProofLatch? = nil, failWrite: Bool = false) {
        self.promptGate = promptGate; self.failWrite = failWrite
    }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) throws -> FollowEffectResult {
        try lease.commit {
            if failWrite { throw AgentError.storage }
            writes.append(.init(content: content, origin: origin))
        }
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) async -> FollowEffectResult {
        let result = lease.commit { prompts.append(prompt) }
        await promptGate?.pauseOnce()
        return result
    }
    func openURL(_ url: URL, lease: FollowEffectLease) -> FollowEffectResult { lease.commit { opens.append(url) } }
    func matches(_ content: ClipboardContent, keep: Bool) -> Bool {
        writes.count == 1 && writes[0].content.data == content.data &&
        writes[0].content.mime == content.mime && writes[0].origin.keep == keep &&
        writes[0].origin.deviceID == "synthetic-proof-sender"
    }
}

actor FollowProofLatch {
    let entered = AsyncSignal(), released = AsyncSignal()
    private var used = false
    func pauseOnce() async {
        guard !used else { return }
        used = true
        await entered.fire(); await released.wait()
    }
}

actor FollowProofSchedule {
    typealias Point = FollowService.ProofPoint
    private var events: [Point] = []
    private var waiters: [(Point, CheckedContinuation<Void, Never>)] = []
    private let gates: [(Point, FollowProofLatch)]
    init(_ gates: [(Point, FollowProofLatch)] = []) { self.gates = gates }
    func observe(_ point: Point) async {
        events.append(point)
        let ready = waiters.filter { $0.0 == point }
        waiters.removeAll { $0.0 == point }
        for (_, waiter) in ready { waiter.resume() }
        for (wanted, gate) in gates where wanted == point { await gate.pauseOnce() }
    }
    func waitFor(_ point: Point) async {
        if !events.contains(point) { await withCheckedContinuation { waiters.append((point, $0)) } }
    }
    func writesStarted() -> [FollowPermission] {
        events.compactMap { if case .permissionWriteWillStart(let value) = $0 { value } else { nil } }
    }
}

struct FollowProofContext: Sendable {
    let fixture: TransferFixture
    let follow: FollowService
    let platform = FollowProofPlatform()
    let sender = "synthetic-proof-sender"
    let tasks = FollowProofTasks()
    let releaseTasks: @Sendable () async -> Void
    init(sleeper: any TransferSleeper = SystemTransferSleeper(),
         releaseTasks: @escaping @Sendable () async -> Void = {}) throws {
        fixture = try TransferFixture()
        follow = FollowService(store: fixture.store, transfers: fixture.service, sleeper: sleeper)
        self.releaseTasks = releaseTasks
    }
    func captureTasks(memorySleeper: (any TransferSleeper)? = nil) async {
        let tasks = tasks
        await follow.setTimerTaskCaptureForTesting { tasks.capture($0) }
        await fixture.service.setMemoryTaskCaptureForTesting({ tasks.capture($0) }, sleeper: memorySleeper)
    }
    func seedText() async throws -> (String, ClipboardContent) {
        let content = ClipboardContent.text("synthetic follow proof")
        var row = TransferRecord(id: "synthetic-item", deviceID: sender, direction: "received",
                                 kind: "text", size: Int64(content.data.count), status: "ok", keep: true)
        row.intent = "follow"; row.clipKind = "text"
        try await fixture.service.history.save(row)
        return (row.id, content)
    }
    func receive(_ item: (String, ClipboardContent)) async throws {
        try await follow.received(deviceID: sender, id: item.0, content: item.1, keep: true, intent: "follow")
    }
    func storedPermission() async throws -> String? {
        try await fixture.store.setting("clipboard.follow_permission." + sender)
    }
    func close() async {
        // Test operations have already joined their results. Stop admission, then drain
        // every captured handle, including timers removed by an earlier answer/stop.
        await follow.stop()
        await fixture.service.setReceivedHandler(nil)
        await fixture.service.stop()
        await tasks.cancelAndJoin(release: releaseTasks)
        await follow.setTimerTaskCaptureForTesting(nil)
        await fixture.service.setMemoryTaskCaptureForTesting(nil)
        #expect(tasks.counts().retained == 0)
        fixture.cleanup()
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }
}

func withFollowProof(_ body: (FollowProofContext) async throws -> Void) async throws {
    let c = try FollowProofContext()
    await c.captureTasks()
    await c.follow.setPlatform(c.platform)
    do { try await body(c) } catch { await c.close(); throw error }
    await c.close()
}

@Suite struct FollowPersistenceTests {
    @Test func overlappingChoicesWaitForRealWriteAdmissionAndCompletion() async throws {
        try await withFollowProof { c in
            let item = try await c.seedText()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            let admission = FollowProofLatch(), completion = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionWriteWillStart(.refused), admission),
                                                (.permissionWriteDidFinish(.refused), completion)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let refuse = Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }
            await admission.entered.wait()
            let grant = Task { try await c.follow.setPermission(.allowed, deviceID: c.sender) }
            await schedule.waitFor(.permissionAdmitted(.allowed))
            let reset = Task { try await c.follow.setPermission(.unset, deviceID: c.sender) }
            await schedule.waitFor(.permissionAdmitted(.unset))
            let receive = Task { try await c.receive(item) }
            await schedule.waitFor(.permissionReadWillWait)
            // All throwing observations are captured, so every task is released/joined first.
            let before = try? await c.storedPermission()
            #expect(before == FollowPermission.allowed.rawValue)
            #expect(await schedule.writesStarted() == [.refused])
            #expect(await c.platform.writes.isEmpty)
            await admission.released.fire()
            await completion.entered.wait()
            let committed = try? await c.storedPermission()
            #expect(committed == FollowPermission.refused.rawValue)
            #expect(await schedule.writesStarted() == [.refused])
            await completion.released.fire()
            let results = [await refuse.result, await grant.result, await reset.result, await receive.result]
            await c.follow.setProofHookForTesting(nil)
            for result in results { try result.get() }
            #expect(await schedule.writesStarted() == [.refused, .allowed, .unset])
            #expect(try await c.storedPermission() == FollowPermission.unset.rawValue)
            #expect(try await c.follow.permission(deviceID: c.sender) == .unset)
            #expect(await c.platform.writes.isEmpty)
            #expect(await c.platform.prompts.count == 1)
        }
    }

    @Test func failedPredecessorDoesNotPoisonSuccessfulExplicitChoice() async throws {
        try await withFollowProof { c in
            let item = try await c.seedText(); try await c.receive(item)
            // Actual SQLite failure, not a replacement Store or synthetic thrown hook.
            try await c.fixture.store.execute("""
                CREATE TRIGGER fail_proof_grant BEFORE INSERT ON settings
                WHEN NEW.key LIKE 'clipboard.follow_permission.%' AND NEW.value='allowed'
                BEGIN SELECT RAISE(FAIL, 'synthetic failure'); END
                """)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionWriteWillStart(.allowed), gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let grant = Task { try await c.follow.setPermission(.allowed, deviceID: c.sender) }
            await gate.entered.wait()
            let refuse = Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }
            await schedule.waitFor(.permissionAdmitted(.refused))
            let read = Task { try await c.follow.permission(deviceID: c.sender) }
            await schedule.waitFor(.permissionReadWillWait)
            await gate.released.fire()
            let grantResult = await grant.result, refuseResult = await refuse.result, readResult = await read.result
            await c.follow.setProofHookForTesting(nil)
            if case .failure(let error) = grantResult { #expect(error as? AgentError == .storage) }
            else { Issue.record("The real permission write should fail") }
            try refuseResult.get()
            #expect(try readResult.get() == .refused)
            #expect(try await c.storedPermission() == FollowPermission.refused.rawValue)
            #expect(await c.platform.writes.isEmpty)
            let row = try await c.fixture.service.status(deviceID: c.sender, id: item.0)
            #expect(row?.text == String(decoding: item.1.data, as: UTF8.self))
        }
    }

    @Test func callerCancellationDoesNotRollBackCommittedChoiceOrAuthorizeStaleDrain() async throws {
        try await withFollowProof { c in
            let item = try await c.seedText(); try await c.receive(item)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionWriteDidFinish(.allowed), gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let grant = Task { try await c.follow.setPermission(.allowed, deviceID: c.sender) }
            await gate.entered.wait()
            grant.cancel()
            #expect((try? await c.storedPermission()) == FollowPermission.allowed.rawValue)
            let refuse = Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }
            await schedule.waitFor(.permissionAdmitted(.refused))
            await gate.released.fire()
            let grantResult = await grant.result, refuseResult = await refuse.result
            await c.follow.setProofHookForTesting(nil)
            // An unstructured persistence task is not cancelled by cancellation of its caller.
            try grantResult.get(); try refuseResult.get()
            #expect(try await c.storedPermission() == FollowPermission.refused.rawValue)
            #expect(await c.platform.writes.isEmpty)
            #expect(await c.follow.prompts().isEmpty)
        }
    }

    @Test func directPermissionReadRetriesWhenRevisionChangesAfterStoreRead() async throws {
        try await withFollowProof { c in
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionReadDidLoad, gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let read = Task { try await c.follow.permission(deviceID: c.sender) }
            await gate.entered.wait()
            let refusal = await Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }.result
            await gate.released.fire()
            let result = await read.result
            await c.follow.setProofHookForTesting(nil)
            try refusal.get()
            #expect(try result.get() == .refused)
        }
    }

    @Test func readRevisionHandshakeRejectsLoadedStaleGrant() async throws {
        try await withFollowProof { c in
            let item = try await c.seedText()
            try await c.follow.setPermission(.allowed, deviceID: c.sender)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionReadDidLoad, gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let receive = Task { try await c.receive(item) }
            await gate.entered.wait()
            let refusal = await Task { try await c.follow.setPermission(.refused, deviceID: c.sender) }.result
            await gate.released.fire()
            let received = await receive.result
            await c.follow.setProofHookForTesting(nil)
            try refusal.get(); try received.get()
            #expect(await c.platform.writes.isEmpty)
            #expect(try await c.follow.permission(deviceID: c.sender) == .refused)
            #expect(try await c.fixture.service.status(deviceID: c.sender, id: item.0)?.text != nil)
        }
    }
}
