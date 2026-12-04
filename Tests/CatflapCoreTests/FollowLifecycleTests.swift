import Foundation
import Testing
@testable import CatflapCore

private enum ProofTransition: String, CaseIterable, Sendable { case stop, detach, replace }
private enum ProofOpenPolicy: String, CaseIterable, Sendable { case ask, always }

/// The real timer task waits here. Wake is an event, not a wall-clock sleep or expire() call.
private actor FollowProofSleeper: TransferSleeper {
    let entered = AsyncSignal()
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    var requested: [Double] = []
    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
    func sleep(seconds: Double) async {
        requested.append(seconds)
        await entered.fire()
        for await _ in stream { break }
    }
    func wake() { continuation.yield(()) }
    func finish() { continuation.finish() }
}

@Suite struct FollowLifecycleTests {
    @Test(arguments: ProofTransition.allCases)
    private func suspendedReplayCannotDispatchNextPromptAcrossLifetime(transition: ProofTransition) async throws {
        try await withFollowProof { c in
            await c.follow.setPlatform(nil)
            try await c.follow.received(deviceID: c.sender, id: "synthetic-first", content: .text("synthetic first"), keep: false, intent: "follow")
            try await c.follow.received(deviceID: "synthetic-other", id: "synthetic-second", content: .text("synthetic second"), keep: false, intent: "follow")
            let expectedIDs = Set(await c.follow.prompts().map(\.id))
            #expect(expectedIDs.count == 2)
            let gate = FollowProofLatch(), old = FollowProofPlatform(), replacement = FollowProofPlatform()
            await old.configure(promptGate: gate)
            let attaching = Task { await c.follow.setPlatform(old) }
            await gate.entered.wait()
            switch transition {
            case .stop: await c.follow.stop()
            case .detach: await c.follow.setPlatform(nil)
            case .replace: await c.follow.setPlatform(replacement)
            }
            await gate.released.fire(); await attaching.value
            // The first callback was already dispatched. No promise to undo it is invented.
            #expect(await old.prompts.count == 1)
            #expect(await old.writes.isEmpty)
            #expect(await old.opens.isEmpty)
            if transition == .replace {
                #expect(Set(await replacement.prompts.map(\.id)) == expectedIDs)
                #expect(await replacement.prompts.count == 2)
            } else { #expect(await replacement.prompts.isEmpty) }
            #expect(await c.follow.pendingCountForTesting() == (transition == .stop ? 0 : 2))
        }
    }

    @Test(arguments: ProofTransition.allCases, ProofOpenPolicy.allCases)
    private func suspendedPolicyLookupCannotPromptOrOpenAcrossLifetime(transition: ProofTransition, policy: ProofOpenPolicy) async throws {
        try await withFollowProof { c in
            try await c.follow.setOpenPolicy(policy == .always ? .always : .ask, deviceID: c.sender)
            let gate = FollowProofLatch()
            let schedule = FollowProofSchedule([(.openPolicyDidLoad, gate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let receive = Task {
                try await c.follow.received(deviceID: c.sender, id: "synthetic-link", content: .text("https://example.invalid/proof"), keep: false, intent: "open")
            }
            await gate.entered.wait()
            let replacement = FollowProofPlatform()
            switch transition {
            case .stop: await c.follow.stop()
            case .detach: await c.follow.setPlatform(nil)
            case .replace: await c.follow.setPlatform(replacement)
            }
            await gate.released.fire()
            let result = await receive.result
            await c.follow.setProofHookForTesting(nil)
            try result.get()
            #expect(await c.platform.opens.isEmpty)
            #expect(await c.platform.prompts.isEmpty)
            #expect(await replacement.opens.isEmpty)
            #expect(await replacement.prompts.isEmpty)
            #expect(await c.follow.pendingCountForTesting() == 0)
        }
    }

    @Test func livePromptAndOpenCallbacksAreObservablePositiveControls() async throws {
        try await withFollowProof { c in
            try await c.follow.received(deviceID: c.sender, id: "synthetic-ask", content: .text("HTTPS://EXAMPLE.INVALID/proof"), keep: false, intent: "open")
            let prompt = try #require(await c.platform.prompts.first)
            #expect(prompt.kind == "open")
            #expect(prompt.url == "https://example.invalid/proof")
            #expect(await c.platform.opens.isEmpty)
            try await c.follow.answer(id: prompt.id, allow: true)
            #expect(await c.platform.opens.map(\.absoluteString) == ["https://example.invalid/proof"])
            try await c.follow.setOpenPolicy(.always, deviceID: c.sender)
            try await c.follow.received(deviceID: c.sender, id: "synthetic-always", content: .text("https://example.invalid/always"), keep: false, intent: "open")
            #expect(await c.platform.prompts.count == 1)
            #expect(await c.platform.opens.map(\.absoluteString) == ["https://example.invalid/proof", "https://example.invalid/always"])
        }
    }

    @Test func controlledSleeperAutonomouslyExpiresPendingWithoutReadOrManualExpire() async throws {
        let f = try TransferFixture()
        let clock = TestClock(), sleeper = FollowProofSleeper(), platform = FollowProofPlatform()
        let follow = FollowService(store: f.store, transfers: f.service, clock: clock, sleeper: sleeper)
        let tasks = FollowProofTasks()
        await follow.setTimerTaskCaptureForTesting { tasks.capture($0) }
        await follow.setPlatform(platform)
        do {
            try await follow.received(deviceID: "synthetic-proof-sender", id: "synthetic-expiry", content: .text("synthetic held"), keep: true, intent: "follow")
            await sleeper.entered.wait()
            let timers = await follow.timerTasksForTesting()
            #expect(timers.count == 1)
            #expect(await follow.pendingCountForTesting() == 1)
            #expect(await sleeper.requested == [600])
            clock.advance(601)
            await sleeper.wake()
            for timer in timers { await timer.value }
            // These observations do not themselves run expiry, unlike prompts()/answer().
            #expect(await follow.pendingCountForTesting() == 0)
            #expect(await follow.timerTasksForTesting().isEmpty)
            #expect(await platform.writes.isEmpty)
            #expect(await platform.opens.isEmpty)
        } catch {
            let timers = await follow.timerTasksForTesting()
            await follow.stop(); await sleeper.finish()
            for timer in timers { await timer.value }
            await tasks.cancelAndJoin { await sleeper.finish() }
            await follow.setTimerTaskCaptureForTesting(nil)
            await f.service.stop(); f.cleanup(); throw error
        }
        await follow.stop()
        await tasks.cancelAndJoin { await sleeper.finish() }
        await follow.setTimerTaskCaptureForTesting(nil)
        #expect(tasks.counts().retained == 0)
        await f.service.stop(); f.cleanup()
    }

    @Test func stoppingCancelsAndJoinsControlledTimerWithoutAdvancingTime() async throws {
        let f = try TransferFixture()
        let sleeper = FollowProofSleeper()
        let follow = FollowService(store: f.store, transfers: f.service, sleeper: sleeper)
        let tasks = FollowProofTasks()
        await follow.setTimerTaskCaptureForTesting { tasks.capture($0) }
        do {
            try await follow.received(deviceID: "synthetic-proof-sender", id: "synthetic-cancel", content: .text("synthetic held"), keep: false, intent: "follow")
            await sleeper.entered.wait()
            let timers = await follow.timerTasksForTesting()
            #expect(timers.count == 1)
            await follow.stop()
            for timer in timers { await timer.value }
            #expect(await follow.pendingCountForTesting() == 0)
            #expect(await follow.timerTasksForTesting().isEmpty)
        } catch {
            let timers = await follow.timerTasksForTesting()
            await follow.stop(); await sleeper.finish()
            for timer in timers { await timer.value }
            await tasks.cancelAndJoin { await sleeper.finish() }
            await follow.setTimerTaskCaptureForTesting(nil)
            await f.service.stop(); f.cleanup(); throw error
        }
        await follow.stop()
        await tasks.cancelAndJoin { await sleeper.finish() }
        await follow.setTimerTaskCaptureForTesting(nil)
        #expect(tasks.counts().retained == 0)
        await f.service.stop(); f.cleanup()
    }
}
