import Foundation
import Testing
@testable import CatflapCore

private actor ConsentSurfaceSignal {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func fire() { fired = true; let saved = waiters; waiters = []; for waiter in saved { waiter.resume() } }
    func wait() async { if !fired { await withCheckedContinuation { waiters.append($0) } } }
}
/// Real runtime, services, Unix socket and CLI; no native desktop or relay server.
private struct ConsentSurface: Sendable {
    let paths: AgentPaths
    let runtime: AgentRuntime
    let peers: PeerService
    let follow: FollowService
    let transfers: TransferService
    let server: ControlServer
    let listener: Task<Void, Never>
    let executable: URL
    static func make() async throws -> ConsentSurface {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cs-" + UUID().uuidString.prefix(8))
        let paths = try AgentPaths(directory: directory)
        let seed = try Store(paths: paths)
        try await seed.saveDevice(.init(id: "peer", name: "Synthetic peer", clientPublicKey: "synthetic", address: "synthetic", pairSecret: Data([1]), build: "test", pairedAt: Date()))
        try await seed.setSetting("clipboard.follow_permission.peer", value: "allowed")
        try await seed.setSetting("links.open_policy.peer", value: "always")
        try await seed.execute("PRAGMA user_version=3")
        let runtime = try AgentRuntime(paths: paths)
        let pairing = await PairingService.install(on: runtime)
        let store = await runtime.store
        let transfers = TransferService(store: store, inbox: try TransferInbox(directory: directory.appendingPathComponent("inbox")))
        let follow = FollowService(store: store, transfers: transfers)
        let clipboard = ClipboardService(history: ClipboardHistory(store: store), transfers: transfers, store: store, directory: directory)
        await follow.install(on: runtime, clipboard: clipboard)
        let server = try ControlServer(paths: paths, lock: AgentLock(paths: paths))
        let listener = Task { await server.run { await runtime.handle($0) } }
        let executable = try harnessCatflapExecutable()
        return .init(paths: paths, runtime: runtime, peers: pairing.peers, follow: follow, transfers: transfers, server: server, listener: listener, executable: executable)
    }
    func command(_ arguments: [String], json: Bool = true) async throws -> CommandResult {
        try await onThread { try runHarnessProcess(executable, arguments: arguments + ["--data-dir", paths.directory.path] + (json ? ["--json"] : [])) }
    }
    func close() async throws {
        server.stop(); await listener.value; await follow.drain(); await transfers.stop(); await runtime.stop()
        try FileManager.default.removeItem(at: paths.directory)
        #expect(!FileManager.default.fileExists(atPath: paths.directory.path))
    }
}
@Suite(.timeLimit(.minutes(1))) struct ConsentPolicyE2E {
    @Test func realCLIMigratesReconfirmsUnpairsAndKeepsHistory() async throws {
        let c = try await ConsentSurface.make()
        do {
            let initial = try await c.command(["follow", "--device", "peer"]).decode(FollowSettings.self)
            #expect(initial.permission == .unset && initial.openPolicy == .ask)
            #expect(try await c.command(["follow", "--device", "peer", "--permission", "allowed"]).code == 0)
            #expect(try await c.command(["follow", "--device", "peer", "--open-links", "always"]).code == 0)
            let reopened = try Store(paths: c.paths)
            #expect(try await reopened.setting("clipboard.follow_permission.peer") == "allowed")
            #expect(try await reopened.setting("links.open_policy.peer") == "always")
            try await c.runtime.store.saveHistory(.init(id: "history", deviceID: "peer", timestamp: Date(), direction: "received", kind: "text", size: 4, status: "ok", text: "kept", path: nil))
            let removed = try await c.command(["unpair", "peer"], json: false)
            #expect(removed.code == 0)
            let truthfulRemoval = String(decoding: removed.output, as: UTF8.self).hasPrefix("Removed ")
            #expect(truthfulRemoval)
            #expect(try await c.runtime.store.devices().isEmpty)
            #expect(try await c.runtime.store.setting("clipboard.follow_permission.peer") == nil)
            #expect(try await c.runtime.store.setting("links.open_policy.peer") == nil)
            #expect(try await c.runtime.store.history().count == 1)
            let refused = try await c.command(["follow", "--device", "peer", "--permission", "allowed"])
            #expect(refused.code != 0)
        } catch { try await c.close(); throw error }
        try await c.close()
    }
    @Test func slowRevocationNeverPrintsRemovedAndOwnedWorkCompletes() async throws {
        let c = try await ConsentSurface.make()
        let entered = ConsentSurfaceSignal(), release = ConsentSurfaceSignal(), finished = ConsentSurfaceSignal()
        await c.peers.setUnpairHooksForTesting(before: { await entered.fire(); await release.wait() }, after: { await finished.fire() })
        let command = Task { try await c.command(["unpair", "peer"], json: false) }
        await entered.wait()
        let result = await command.result
        if case .success(let reply) = result {
            #expect(reply.code != 0)
            let claimedRemoved = String(decoding: reply.output, as: UTF8.self).contains("Removed ")
            #expect(!claimedRemoved)
            #expect((try? await c.runtime.store.devices().count) == 1)
        } else { Issue.record("CLI did not return its bounded domain response") }
        await release.fire(); await finished.wait()
        #expect((try? await c.runtime.store.devices().isEmpty) == true)
        try await c.close()
        _ = try result.get()
    }
}
