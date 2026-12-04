import Foundation
import Testing
@testable import CatflapCore

/// Fixture-local ownership, not a production task history. Capture is synchronous so a
/// replacement/answer/stop cannot discard a handle before the fixture owns it.
final class FollowProofTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var joined = 0
    func capture(_ task: Task<Void, Never>) { lock.withLock { tasks.append(task) } }
    func counts() -> (retained: Int, joined: Int) { lock.withLock { (tasks.count, joined) } }
    func cancelAndJoin(release: @Sendable () async -> Void = {}) async {
        let owned = lock.withLock { tasks }
        for task in owned { task.cancel() }
        await release()
        for task in owned { await task.value }
        lock.withLock { joined += owned.count; tasks.removeFirst(owned.count) }
    }
}

/// Keep cancellation unwind suspended until teardown explicitly releases it. Neither
/// cancellation nor an empty service registry means this sleeper has finished.
private actor CleanupProofSleeper: TransferSleeper {
    private let release = AsyncSignal()
    private var entered = 0
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var directory: URL?
    private var requested: [Double] = []
    private var completions: [(cancelled: Bool, filesPresent: Bool)] = []
    func watch(_ directory: URL) { self.directory = directory }
    func sleep(seconds: Double) async {
        requested.append(seconds); entered += 1
        let ready = waiters.filter { $0.0 <= entered }; waiters.removeAll { $0.0 <= entered }
        for (_, waiter) in ready { waiter.resume() }
        await release.wait()
        completions.append((Task.isCancelled, directory.map { FileManager.default.fileExists(atPath: $0.path) } ?? false))
    }
    func waitForEntries(_ count: Int) async {
        if entered < count { await withCheckedContinuation { waiters.append((count, $0)) } }
    }
    func finish() async { await release.fire() }
    func completed() -> Int { completions.count }
    func allCancelledWhileFilesExisted() -> Bool { !completions.isEmpty && completions.allSatisfy { $0.cancelled && $0.filesPresent } }
    func durations() -> [Double] { requested }
}

private enum CleanupTimerPath: CaseIterable, Sendable { case answeredReplacement, earlyStop, explicitPermission }
private enum CleanupMemoryKind: CaseIterable, Sendable { case text, image }

@Suite(.timeLimit(.minutes(1))) struct FollowTaskCleanupTests {
    @Test(arguments: CleanupTimerPath.allCases)
    private func removedTimersFinishBeforeFixtureFilesDisappear(path: CleanupTimerPath) async throws {
        let sleeper = CleanupProofSleeper()
        let c = try FollowProofContext(sleeper: sleeper, releaseTasks: { await sleeper.finish() })
        await sleeper.watch(c.fixture.directory); await c.captureTasks()
        await c.follow.setPlatform(c.platform)
        do {
            let item = try await c.seedText()
            try await c.receive(item)
            await sleeper.waitForEntries(1)
            var expected = 1
            switch path {
            case .answeredReplacement:
                try await c.receive(item)
                expected = 2; await sleeper.waitForEntries(2)
                let prompt = try #require(await c.platform.prompts.first)
                try await c.follow.answer(id: prompt.id, allow: false)
            case .earlyStop: await c.follow.stop()
            case .explicitPermission: try await c.follow.setPermission(.refused, deviceID: c.sender)
            }
            #expect(await c.follow.timerTasksForTesting().isEmpty)
            #expect(await sleeper.completed() == 0)
            #expect(c.tasks.counts().retained == expected)
            await c.close()
            // This witness comes from the actual sleeper unwind, not the registry.
            #expect(await sleeper.completed() == expected)
            #expect(await sleeper.allCancelledWhileFilesExisted())
            #expect(c.tasks.counts().joined == expected)
            #expect(c.tasks.counts().retained == 0)
            #expect(!FileManager.default.fileExists(atPath: c.fixture.directory.path))
        } catch {
            await c.follow.stop(); await c.tasks.cancelAndJoin { await sleeper.finish() }
            await c.close(); throw error
        }
        // Also clean up the intentionally red baseline, which did not drain its ledger.
        await c.tasks.cancelAndJoin { await sleeper.finish() }
    }

    @Test(arguments: CleanupMemoryKind.allCases, [false, true])
    private func memoryReceiptTasksFinishEvenAfterCopyEvictsValue(kind: CleanupMemoryKind, evict: Bool) async throws {
        let sleeper = CleanupProofSleeper()
        let c = try FollowProofContext(releaseTasks: { await sleeper.finish() })
        await sleeper.watch(c.fixture.directory); await c.captureTasks(memorySleeper: sleeper)
        do {
            let image = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] + Array(repeating: 0x42, count: 40))
            let payload = kind == .text ? Data("synthetic cleanup".utf8) : image
            var bytes = try WireCodec.frame(TransferOffer(id: "synthetic-memory", kind: kind == .text ? "text" : "image", name: "synthetic.png",
                size: Int64(payload.count), mime: kind == .text ? "text/plain" : "image/png", keep: false, sha256: transferHash(payload)))
            bytes.append(payload); bytes.append(try WireCodec.frame(TransferDone(sha256: transferHash(payload))))
            let script = TransferScript(bytes)
            await c.fixture.service.receive(deviceID: c.sender, connection: WireConnection(script))
            #expect(try await script.frames().map(\.type) == ["accept", "ack"])
            await sleeper.waitForEntries(1)
            #expect(await sleeper.durations() == [600])
            let now = Date().addingTimeInterval(evict ? 601 : 0)
            if kind == .text {
                let copied = try await c.fixture.service.copyText(deviceID: c.sender, id: "synthetic-memory", now: now)
                #expect(evict ? copied == nil : copied == String(decoding: payload, as: UTF8.self))
            } else {
                let copied = try await c.fixture.service.copyImage(deviceID: c.sender, id: "synthetic-memory", now: now)
                #expect(evict ? copied == nil : copied?.data == payload)
            }
            #expect(await sleeper.completed() == 0)
            await c.close()
            #expect(await sleeper.completed() == 1)
            #expect(await sleeper.allCancelledWhileFilesExisted())
            #expect(c.tasks.counts().joined == 1)
            #expect(c.tasks.counts().retained == 0)
            #expect(!FileManager.default.fileExists(atPath: c.fixture.directory.path))
        } catch {
            await c.tasks.cancelAndJoin { await sleeper.finish() }; await c.close(); throw error
        }
        await c.tasks.cancelAndJoin { await sleeper.finish() }
    }

    @Test func realMemorySleepIsCancelledAndJoinedWithoutWaitingForExpiry() async throws {
        let c = try FollowProofContext()
        await c.captureTasks()
        do {
            let input = try transferInput(id: "synthetic-real-sleep", kind: "text", keep: false)
            await c.fixture.service.receive(deviceID: c.sender, connection: WireConnection(TransferScript(input)))
            #expect(try await c.fixture.service.copyText(deviceID: c.sender, id: "synthetic-real-sleep") != nil)
            #expect(c.tasks.counts().retained == 1)
            await c.close()
            #expect(c.tasks.counts().joined == 1)
            #expect(c.tasks.counts().retained == 0)
        } catch { await c.tasks.cancelAndJoin(); await c.close(); throw error }
        await c.tasks.cancelAndJoin()
    }
}
