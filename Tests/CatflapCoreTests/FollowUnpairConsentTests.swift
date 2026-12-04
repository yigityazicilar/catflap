import Foundation
import Testing
@testable import CatflapCore

/// Synthetic identities; never start a relay or native adapter.
struct ConsentContext: Sendable {
    let paths: AgentPaths
    let runtime: AgentRuntime
    let peers: PeerService
    let follow: FollowService
    let transfers: TransferService
    let platform = ConsentPlatform()
    let tasks = FollowProofTasks()
    static func make(sleeper: any TransferSleeper = SystemTransferSleeper()) async throws -> ConsentContext {
        let paths = try storeTestPaths()
        let runtime = try AgentRuntime(paths: paths)
        let pairing = await PairingService.install(on: runtime)
        let store = await runtime.store
        let transfers = TransferService(store: store, inbox: try TransferInbox(directory: paths.directory.appendingPathComponent("inbox")))
        let follow = FollowService(store: store, transfers: transfers, sleeper: sleeper)
        let c = ConsentContext(paths: paths, runtime: runtime, peers: pairing.peers, follow: follow, transfers: transfers)
        await runtime.provide(follow)
        await follow.setTimerTaskCaptureForTesting { c.tasks.capture($0) }
        await follow.setPlatform(c.platform)
        try await runtime.store.saveDevice(consentDevice("peer"))
        return c
    }
    func close() async {
        await follow.drain(); await transfers.stop(); await tasks.cancelAndJoin()
        await runtime.stop(); removeStoreTestPaths(paths)
        #expect(tasks.counts().retained == 0)
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
    }
}
func consentDevice(_ id: String) -> DeviceRecord {
    .init(id: id, name: "Synthetic peer", clientPublicKey: "synthetic-key", address: "synthetic-address",
          pairSecret: Data(repeating: 1, count: 32), build: "test", pairedAt: Date())
}
func withConsent(_ body: (ConsentContext) async throws -> Void) async throws {
    let c = try await ConsentContext.make()
    do { try await body(c) } catch { await c.close(); throw error }
    await c.close()
}
actor ConsentPlatform: FollowPlatform {
    var withdrawn: [String] = []
    var writes = 0, opens = 0, presentations = 0
    var heldLeases: [FollowEffectLease] = []
    var hold = false
    func holdEffects() { hold = true }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) -> FollowEffectResult {
        if hold { heldLeases.append(lease); return .rejected }
        return lease.commit { writes += 1 }
    }
    func openURL(_ url: URL, lease: FollowEffectLease) -> FollowEffectResult {
        if hold { heldLeases.append(lease); return .rejected }
        return lease.commit { opens += 1 }
    }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) -> FollowEffectResult {
        if hold { heldLeases.append(lease); return .rejected }
        return lease.commit { presentations += 1 }
    }
    func withdrawPrompt(id: String, lifetime: UUID) { withdrawn.append(id) }
    func retire(lifetime: UUID) {}
    func commitHeld() -> [FollowEffectResult] { heldLeases.map { $0.commit {} } }
}
@Suite(.timeLimit(.minutes(1))) struct FollowUnpairConsentTests {
    @Test func earlierPairingCannotReopenOverlappingUnpairFence() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.runtime.store.saveDevice(consentDevice("other"))
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            let before = FollowProofLatch(), after = FollowProofLatch()
            await c.peers.setPairingProofHookForTesting { point in
                switch point {
                case .beforeSave: await before.pauseOnce()
                case .afterConsent: await after.pauseOnce()
                }
            }
            let pairing = Task { try await c.peers.commitPairing(consentDevice("peer")) }
            await before.entered.wait()
            let fences = ConsentFenceCounter()
            await c.peers.setUnpairHooksForTesting(before: { await fences.arrive() })
            let first = Task { try await c.peers.unpair(deviceID: "peer") }
            let second = Task { try await c.peers.unpair(deviceID: "peer") }
            await fences.both.wait()
            await before.released.fire(); await after.entered.wait()
            do {
                try await c.follow.received(deviceID: "peer", id: "window-follow", content: .text("synthetic"), keep: true, intent: "follow")
                try await c.follow.received(deviceID: "peer", id: "window-open", content: .text("https://example.invalid/"), keep: true, intent: "open")
                #expect(await c.platform.writes == 0)
                #expect(await c.platform.opens == 0)
                var grantRefused = false, policyRefused = false
                do { try await c.follow.setPermission(.unset, deviceID: "peer") }
                catch { grantRefused = true }
                do { try await c.follow.setOpenPolicy(.ask, deviceID: "peer") }
                catch { policyRefused = true }
                #expect(grantRefused)
                #expect(policyRefused)
                try await c.follow.received(deviceID: "peer", id: "window-question", content: .text("synthetic"), keep: true, intent: "follow")
                #expect(await c.platform.presentations == 0)
                #expect(await c.follow.pendingCountForTesting() == 0)
                for question in await c.follow.prompts() { try await c.follow.answer(id: question.id, allow: true) }
                #expect(await c.platform.writes == 0)
                #expect(c.follow.admitLocalCopy().commit {} == .committed)
                try await c.follow.setPermission(.allowed, deviceID: "other")
                try await c.follow.received(deviceID: "other", id: "unrelated", content: .text("synthetic"), keep: true, intent: "follow")
                #expect(await c.platform.writes == 1)
            } catch {
                await after.released.fire(); _ = await pairing.result; _ = await first.result; _ = await second.result
                throw error
            }
            await after.released.fire()
            let paired = await pairing.result
            let removals = [await first.result, await second.result]
            try paired.get()
            #expect(removals.filter { if case .success = $0 { return true }; return false }.count == 1)
            await c.peers.setPairingProofHookForTesting(nil)
            await c.peers.setUnpairHooksForTesting()
            try await c.peers.commitPairing(consentDevice("peer"))
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .ask)
            let writesBeforeFreshConsent = await c.platform.writes
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.received(deviceID: "peer", id: "new-consent", content: .text("synthetic"), keep: true, intent: "follow")
            #expect(try await c.follow.permission(deviceID: "peer") == .allowed)
            #expect(await c.platform.writes == writesBeforeFreshConsent + 1)
        }
    }

    @Test func pairingStartedInsidePendingUnpairCannotReopenConsent() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            let pending = FollowProofLatch()
            await c.peers.setUnpairHooksForTesting(before: { await pending.pauseOnce() })
            let removal = Task { try await c.peers.unpair(deviceID: "peer") }
            await pending.entered.wait()
            do {
                try await c.peers.commitPairing(consentDevice("peer"))
                try await c.follow.received(deviceID: "peer", id: "pending-follow", content: .text("synthetic"), keep: true, intent: "follow")
                try await c.follow.received(deviceID: "peer", id: "pending-open", content: .text("https://example.invalid/"), keep: true, intent: "open")
                #expect(await c.platform.writes == 0)
                #expect(await c.platform.opens == 0)
                var refused = false
                do { try await c.follow.setPermission(.allowed, deviceID: "peer") } catch { refused = true }
                #expect(refused)
            } catch {
                await pending.released.fire(); _ = await removal.result; throw error
            }
            await pending.released.fire(); _ = try await removal.value
            await c.peers.setUnpairHooksForTesting()
            try await c.peers.commitPairing(consentDevice("peer"))
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            let previous = await c.platform.writes
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.received(deviceID: "peer", id: "later-consent", content: .text("synthetic"), keep: true, intent: "follow")
            #expect(await c.platform.writes == previous + 1)
        }
    }
    @Test(arguments: [false, true]) func alreadyTakenOpenCannotInvokeTerminalClosureAfterUnpair(repair: Bool) async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            let platform = ConsentHeldOpenPlatform()
            await c.follow.setPlatform(platform)
            try await c.follow.received(deviceID: "peer", id: "open-answer", content: .text("https://example.invalid/"), keep: true, intent: "open")
            let id = try #require(await c.follow.prompts().first?.id)
            let answer = Task { try await c.follow.answer(id: id, allow: true) }
            await platform.open.entered.wait()
            do {
                _ = try await c.peers.unpair(deviceID: "peer")
                if repair {
                    try await c.peers.commitPairing(consentDevice("peer"))
                    try await c.follow.setOpenPolicy(.always, deviceID: "peer")
                }
            } catch {
                await platform.open.released.fire(); _ = await answer.result; throw error
            }
            await platform.open.released.fire()
            try await answer.value
            #expect(await platform.invoked == 0)
            #expect(await platform.outcomes == [.rejected])
            if repair {
                try await c.follow.received(deviceID: "peer", id: "fresh-open", content: .text("https://example.invalid/"), keep: true, intent: "open")
                #expect(await platform.invoked == 1)
                #expect(await platform.outcomes == [.rejected, .committed])
            }
        }
    }
    @Test(arguments: [false, true]) func replacedAndAlreadyRetiringWorkIsJoinedPerDevice(takeBeforeUnpair: Bool) async throws {
        let sleeper = ConsentIndexedSleeper()
        let c = try await ConsentContext.make(sleeper: sleeper)
        let platform = ConsentWithdrawalPlatform(), joining = AsyncSignal(), joined = ConsentJoinedWork()
        var removal: Task<Bool, Error>?
        do {
            await c.peers.setRebuildForTesting { _ in }
            await c.follow.setPlatform(platform)
            try await c.runtime.store.saveDevice(consentDevice("other"))
            try await c.follow.received(deviceID: "peer", id: "first", content: .text("https://example.invalid/"), keep: true, intent: "open")
            let first = try #require(await c.follow.prompts().first?.id)
            await sleeper.entries[0].wait()
            try await c.follow.received(deviceID: "peer", id: "replacement", content: .text("https://example.invalid/"), keep: true, intent: "open")
            let second = try #require(await c.follow.prompts().first?.id)
            await sleeper.entries[1].wait(); await platform.entered(first)
            if takeBeforeUnpair {
                try await c.follow.answer(id: second, allow: false)
                await platform.entered(second)
            }
            try await c.follow.received(deviceID: "other", id: "unrelated", content: .text("https://example.invalid/"), keep: true, intent: "open")
            await sleeper.entries[2].wait()
            let other = try #require(await c.follow.prompts().first(where: { $0.deviceID == "other" })?.id)
            let progress = UnpairProgress()
            await c.follow.setProofHookForTesting { point in
                switch point {
                case .deviceDrainWillJoin("peer"): await joining.fire()
                case .deviceTimerDidJoin("peer"):
                    let count = await joined.timer()
                    #expect(await sleeper.completed.count >= count)
                case .deviceWithdrawalDidJoin("peer"):
                    let count = await joined.withdrawal()
                    #expect(await platform.completed.count >= count)
                default: break
                }
            }
            let work = Task { try await c.peers.unpair(deviceID: "peer", progress: progress) }
            removal = work
            await joining.wait(); await platform.entered(second)
            #expect(!progress.removed)
            #expect(await sleeper.completed.isEmpty)
            await sleeper.releases[0].fire(); await sleeper.finishes[0].wait()
            #expect(!progress.removed)
            await sleeper.releases[1].fire(); await sleeper.finishes[1].wait()
            #expect(!progress.removed)
            await platform.release(first); await platform.finished(first)
            #expect(!progress.removed)
            await platform.release(second); await platform.finished(second)
            _ = try await work.value
            #expect(progress.removed)
            #expect(await joined.timers == 2)
            #expect(await joined.withdrawals == 2)
            #expect(await sleeper.completed == [0, 1])
            #expect(await sleeper.cancelled == [0, 1])
            #expect(Set(await platform.completed) == Set([first, second]))
            #expect(await c.follow.prompts().map(\.id) == [other])
            #expect(c.follow.admitLocalCopy().commit {} == .committed)
            await sleeper.releases[2].fire(); await sleeper.finishes[2].wait()
            #expect(await sleeper.cancelled == [0, 1])
        } catch {
            await sleeper.releaseAll(); await platform.releaseAll()
            if let removal { _ = await removal.result }
            await c.close(); throw error
        }
        await sleeper.releaseAll(); await platform.releaseAll()
        await c.close()
        #expect(c.tasks.counts().joined == 3)
        #expect(await sleeper.completed.count == 3)
    }
    @Test func retainedHistoryClipboardAndFileBytesSurviveFailedUnpairAndRetry() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.runtime.store.saveDevice(consentDevice("other"))
            for id in ["peer", "other"] {
                try await c.follow.setPermission(.allowed, deviceID: id)
                try await c.follow.setOpenPolicy(.always, deviceID: id)
            }
            try await c.follow.setTarget("other")
            let text = "synthetic retained Ω\n", bytes = Data((0...255).map(UInt8.init))
            let file = c.paths.directory.appendingPathComponent("retained.bin")
            try bytes.write(to: file)
            try await c.runtime.store.saveHistory(.init(id: "text", deviceID: "peer", timestamp: Date(), direction: "received", kind: "text", size: Int64(text.utf8.count), status: "ok", text: text, path: nil))
            try await c.runtime.store.saveHistory(.init(id: "file", deviceID: "peer", timestamp: Date(), direction: "received", kind: "file", size: Int64(bytes.count), status: "ok", text: nil, path: file.path))
            try await c.runtime.store.execute("INSERT INTO clipboard(id,timestamp,kind,content,kept) VALUES('retained',1,'image',?,1)", bindings: [.blob(bytes)])
            let before = try await c.runtime.store.query("SELECT * FROM history ORDER BY id")
            let clipboard = try await c.runtime.store.query("SELECT * FROM clipboard ORDER BY id")
            try await c.runtime.store.execute("CREATE TRIGGER retained_fail BEFORE DELETE ON devices BEGIN SELECT RAISE(ABORT,'synthetic'); END")
            let failed = await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))
            #expect(!failed.ok)
            for retry in [false, true] {
                if retry {
                    try await c.runtime.store.execute("DROP TRIGGER retained_fail")
                    #expect(await c.runtime.handle(.init("unpair", arguments: ["device": "peer"])).ok)
                }
                let rows = try await c.runtime.store.query("SELECT * FROM history ORDER BY id")
                let clips = try await c.runtime.store.query("SELECT * FROM clipboard ORDER BY id")
                let rowBytesEqual = rows == before, clipboardBytesEqual = clips == clipboard
                let fileBytesEqual = try Data(contentsOf: file) == bytes
                #expect(rowBytesEqual && clipboardBytesEqual && fileBytesEqual)
                #expect(try await c.follow.permission(deviceID: "other") == .allowed)
                #expect(try await c.follow.openPolicy(deviceID: "other") == .always)
                #expect(try await c.follow.target() == "other")
            }
        }
    }
    @Test func realUnpairClearsApprovalsAndTargetRetainsHistory() async throws {
        try await withConsent { c in
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            try await c.follow.setTarget("peer")
            let row = HistoryRecord(id: "history", deviceID: "peer", timestamp: Date(), direction: "received", kind: "text", size: 4, status: "ok", text: "kept", path: nil)
            try await c.runtime.store.saveHistory(row)
            _ = try await c.peers.unpair(deviceID: "peer")
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .ask)
            #expect(try await c.follow.target() == nil)
            #expect(try await c.runtime.store.devices().isEmpty)
            #expect(try await c.runtime.store.history().count == 1)
            #expect(c.follow.admitLocalCopy().commit {} == .committed)
        }
    }
    @Test func realControlUnpairWithdrawsBothExactQuestionsAndRejectsStaleLeases() async throws {
        try await withConsent { c in
            await c.platform.holdEffects()
            try await c.follow.received(deviceID: "peer", id: "follow", content: .text("synthetic"), keep: true, intent: "follow")
            try await c.follow.received(deviceID: "peer", id: "open", content: .text("https://example.invalid/"), keep: true, intent: "open")
            let ids = Set(await c.follow.prompts().map(\.id))
            #expect(ids.count == 2)
            let reply = await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))
            #expect(reply.ok)
            #expect(await c.follow.pendingCountForTesting() == 0)
            #expect(Set(await c.platform.withdrawn) == ids)
            #expect(await c.platform.commitHeld() == [.rejected, .rejected])
            for id in ids {
                do { try await c.follow.answer(id: id, allow: true); Issue.record("Removed question accepted") }
                catch { #expect(error as? ClipboardFailure == .missing) }
            }
        }
    }
    @Test func directStoreRemovalIsAtomicAndDoesNotClearOtherPeer() async throws {
        try await withConsent { c in
            try await c.runtime.store.saveDevice(consentDevice("other"))
            for id in ["peer", "other"] {
                try await c.follow.setPermission(.allowed, deviceID: id)
                try await c.follow.setOpenPolicy(.always, deviceID: id)
            }
            try await c.follow.setTarget("other")
            try await c.runtime.store.removeDevice(id: "peer")
            #expect(try await c.runtime.store.setting("clipboard.follow_permission.peer") == nil)
            #expect(try await c.runtime.store.setting("links.open_policy.peer") == nil)
            #expect(try await c.follow.permission(deviceID: "other") == .allowed)
            #expect(try await c.follow.openPolicy(deviceID: "other") == .always)
            #expect(try await c.follow.target() == "other")
            #expect(try await c.runtime.store.devices().count == 1)
        }
    }
    @Test func fencePrecedesFirstSuspensionAndDoesNotStopOtherPeerOrLocalCopy() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.runtime.store.saveDevice(consentDevice("other"))
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            await c.platform.holdEffects()
            try await c.follow.received(deviceID: "peer", id: "f", content: .text("synthetic"), keep: true, intent: "follow")
            try await c.follow.received(deviceID: "peer", id: "o", content: .text("https://example.invalid/"), keep: true, intent: "open")
            let gate = FollowProofLatch()
            await c.peers.setUnpairHooksForTesting(before: { await gate.pauseOnce() })
            let work = Task { try await c.peers.unpair(deviceID: "peer") }
            await gate.entered.wait()
            #expect(await c.platform.commitHeld() == [.rejected, .rejected])
            #expect(c.follow.admitLocalCopy().commit {} == .committed)
            let other = await Task { try await c.follow.setPermission(.allowed, deviceID: "other") }.result
            await gate.released.fire()
            let removed = await work.result
            try other.get(); _ = try removed.get()
            #expect(try await c.follow.permission(deviceID: "other") == .allowed)
            #expect(try await c.runtime.store.devices().map(\.id) == ["other"])
        }
    }
    @Test func delayedSettingsCannotRestoreConsentAndSameIDRepairNeedsNewConsent() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            let grantGate = FollowProofLatch(), openGate = FollowProofLatch(), fence = FollowProofLatch()
            let schedule = FollowProofSchedule([(.permissionWriteWillStart(.allowed), grantGate), (.openPolicyWriteWillStart(.always), openGate)])
            await c.follow.setProofHookForTesting { await schedule.observe($0) }
            let grant = Task { try await c.follow.setPermission(.allowed, deviceID: "peer") }
            let always = Task { try await c.follow.setOpenPolicy(.always, deviceID: "peer") }
            await grantGate.entered.wait(); await openGate.entered.wait()
            await c.peers.setUnpairHooksForTesting(before: { await fence.pauseOnce() })
            let removal = Task { try await c.peers.unpair(deviceID: "peer") }
            await fence.entered.wait()
            await fence.released.fire(); await grantGate.released.fire(); await openGate.released.fire()
            _ = await grant.result; _ = await always.result
            _ = try await removal.value
            await c.follow.setProofHookForTesting(nil)
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .ask)
            do { try await c.follow.setPermission(.allowed, deviceID: "peer"); Issue.record("Unpaired grant accepted") }
            catch { if case TransferFailure.unknownDevice = error {} else { Issue.record("Unexpected refusal category") } }
            try await c.peers.commitPairing(consentDevice("peer"))
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(try await c.follow.openPolicy(deviceID: "peer") == .ask)
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            #expect(try await c.follow.permission(deviceID: "peer") == .allowed)
        }
    }
    @Test func takenAnswerAndReceiveCannotCrossUnpairAndRepair() async throws {
        try await withConsent { c in
            await c.peers.setRebuildForTesting { _ in }
            try await c.follow.received(deviceID: "peer", id: "f", content: .text("synthetic"), keep: true, intent: "follow")
            let id = try #require(await c.follow.prompts().first?.id)
            let retain = FollowProofLatch()
            await c.follow.setBeforeRetainForTesting { await retain.pauseOnce() }
            let answer = Task { try await c.follow.answer(id: id, allow: true) }
            await retain.entered.wait()
            let read = FollowProofLatch()
            await c.follow.setProofHookForTesting { point in if point == .permissionReadDidLoad { await read.pauseOnce() } }
            let receive = Task { try await c.follow.received(deviceID: "peer", id: "late", content: .text("synthetic"), keep: true, intent: "follow") }
            await read.entered.wait()
            let removed = await Task { try await c.peers.unpair(deviceID: "peer") }.result
            let repaired = await Task { try await c.peers.commitPairing(consentDevice("peer")) }.result
            await retain.released.fire(); await read.released.fire()
            _ = await answer.result; _ = await receive.result
            _ = try removed.get(); try repaired.get()
            await c.follow.setProofHookForTesting(nil)
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
            #expect(await c.follow.pendingCountForTesting() == 0)
            #expect(await c.platform.writes == 0)
        }
    }
    @Test func slowTimerUnwindGetsTruthfulBoundedReplyAndIsJoinedBeforeRemoval() async throws {
        let sleeper = ConsentSleeper(), finished = AsyncSignal()
        let c = try await ConsentContext.make(sleeper: sleeper)
        do {
            await c.peers.setUnpairHooksForTesting(after: { await finished.fire() })
            try await c.follow.received(deviceID: "peer", id: "timer", content: .text("synthetic"), keep: true, intent: "follow")
            await sleeper.entered.wait()
            let response = await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))
            #expect(!response.ok)
            #expect(await sleeper.completed == false)
            #expect(try await c.runtime.store.devices().count == 1)
            #expect(await c.follow.pendingCountForTesting() == 0)
            await sleeper.release.fire(); await finished.wait()
            #expect(await sleeper.completed)
            #expect(await sleeper.wasCancelled)
            #expect(try await c.runtime.store.devices().isEmpty)
        } catch { await sleeper.release.fire(); await c.close(); throw error }
        await sleeper.release.fire(); await c.close()
    }
    @Test func failedPersistenceIsAtomicFailClosedAndRetryable() async throws {
        try await withConsent { c in
            try await c.follow.setPermission(.allowed, deviceID: "peer")
            try await c.follow.setOpenPolicy(.always, deviceID: "peer")
            await c.platform.holdEffects()
            try await c.follow.received(deviceID: "peer", id: "held", content: .text("synthetic"), keep: true, intent: "follow")
            try await c.runtime.store.execute("CREATE TRIGGER fail_remove BEFORE DELETE ON devices BEGIN SELECT RAISE(ABORT,'synthetic'); END")
            let response = await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))
            #expect(!response.ok)
            #expect(try await c.runtime.store.devices().count == 1)
            #expect(try await c.runtime.store.setting("clipboard.follow_permission.peer") == "allowed")
            #expect(try await c.runtime.store.setting("links.open_policy.peer") == "always")
            #expect(await c.platform.commitHeld() == [.rejected])
            try await c.runtime.store.execute("DROP TRIGGER fail_remove")
            let retry = await c.runtime.handle(.init("unpair", arguments: ["device": "peer"]))
            #expect(retry.ok)
            #expect(try await c.runtime.store.devices().isEmpty)
            #expect(try await c.follow.permission(deviceID: "peer") == .unset)
        }
    }
    @Test func slowRestartReplyClaimsOnlyCompletedRemoval() async throws {
        try await withConsent { c in
            let gate = FollowProofLatch(), finished = AsyncSignal()
            await c.peers.setRebuildForTesting { _ in await gate.pauseOnce() }
            await c.peers.setUnpairHooksForTesting(after: { await finished.fire() })
            let work = Task { await c.runtime.handle(.init("unpair", arguments: ["device": "peer"])) }
            await gate.entered.wait()
            let reply = await work.value
            #expect(reply.ok)
            let result = try? reply.decode(UnpairResult.self)
            #expect(result?.state == "restarting")
            let remainingDevices = try? await c.runtime.store.devices()
            #expect(remainingDevices?.isEmpty == true)
            await gate.released.fire(); await finished.wait()
        }
    }
}
actor ConsentJoinedWork {
    var timers = 0, withdrawals = 0
    func timer() -> Int { timers += 1; return timers }
    func withdrawal() -> Int { withdrawals += 1; return withdrawals }
}
actor ConsentHeldOpenPlatform: FollowPlatform {
    let open = FollowProofLatch()
    var invoked = 0
    var outcomes: [FollowEffectResult] = []
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) -> FollowEffectResult { lease.commit {} }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) -> FollowEffectResult { lease.commit {} }
    func openURL(_ url: URL, lease: FollowEffectLease) async -> FollowEffectResult {
        await open.pauseOnce()
        let result = lease.commit { invoked += 1 }; outcomes.append(result); return result
    }
    func withdrawPrompt(id: String, lifetime: UUID) {}
    func retire(lifetime: UUID) {}
}
actor ConsentIndexedSleeper: TransferSleeper {
    let entries = (0..<3).map { _ in AsyncSignal() }
    let releases = (0..<3).map { _ in AsyncSignal() }
    let finishes = (0..<3).map { _ in AsyncSignal() }
    private var next = 0
    var completed: [Int] = [], cancelled: [Int] = []
    func sleep(seconds: Double) async {
        let id = next; next += 1
        guard id < entries.count else { Issue.record("Unexpected fixture timer"); return }
        await entries[id].fire(); await releases[id].wait()
        completed.append(id); if Task.isCancelled { cancelled.append(id) }
        await finishes[id].fire()
    }
    func releaseAll() async { for signal in releases { await signal.fire() } }
}
actor ConsentWithdrawalPlatform: FollowPlatform {
    private var entries: [String: AsyncSignal] = [:], releases: [String: AsyncSignal] = [:], finishes: [String: AsyncSignal] = [:]
    private var releasedAll = false
    var completed: [String] = []
    private func entry(_ id: String) -> AsyncSignal {
        if let signal = entries[id] { return signal }; let signal = AsyncSignal(); entries[id] = signal; return signal
    }
    private func releaseSignal(_ id: String) -> AsyncSignal {
        if let signal = releases[id] { return signal }; let signal = AsyncSignal(); releases[id] = signal; return signal
    }
    private func finish(_ id: String) -> AsyncSignal {
        if let signal = finishes[id] { return signal }; let signal = AsyncSignal(); finishes[id] = signal; return signal
    }
    func entered(_ id: String) async { await entry(id).wait() }
    func release(_ id: String) async { await releaseSignal(id).fire() }
    func finished(_ id: String) async { await finish(id).wait() }
    func releaseAll() async { releasedAll = true; for signal in releases.values { await signal.fire() } }
    func writeClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, lease: FollowEffectLease) -> FollowEffectResult { lease.commit {} }
    func requestPermission(_ prompt: FollowPrompt, lease: FollowEffectLease) -> FollowEffectResult { lease.commit {} }
    func openURL(_ url: URL, lease: FollowEffectLease) -> FollowEffectResult { lease.commit {} }
    func withdrawPrompt(id: String, lifetime: UUID) async {
        let release = releaseSignal(id)
        await entry(id).fire()
        if !releasedAll { await release.wait() }
        completed.append(id); await finish(id).fire()
    }
    func retire(lifetime: UUID) {}
}
actor ConsentFenceCounter {
    let both = AsyncSignal()
    private var count = 0
    func arrive() async { count += 1; if count == 2 { await both.fire() } }
}
actor ConsentSleeper: TransferSleeper {
    let entered = AsyncSignal(), release = AsyncSignal()
    var completed = false, wasCancelled = false
    func sleep(seconds: Double) async {
        await entered.fire(); await release.wait()
        wasCancelled = Task.isCancelled; completed = true
    }
}
