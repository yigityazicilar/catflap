@testable import CatflapCore
import Foundation
import Tailcat
import Testing

struct SelfHostedRelayTests {
    @Test func acceptsOnlyDNSHostnames() throws {
        #expect(SelfHostedRelay(hostname: "DERP.Example.TEST")?.hostname == "derp.example.test")
        for bad in ["", "https://a.test", "a.test:443", "a.test/path", "a..test", ".a.test", "a.test.", "-x.test", "a-.test", "127.0.0.1", "a.test\u{0}", "user@a.test"] {
            #expect(SelfHostedRelay(hostname: bad) == nil)
        }
    }

    @Test func selectPersistsWithoutRotatingOrMigrating() async throws {
        let paths = try storeTestPaths()
        defer { removeStoreTestPaths(paths) }
        let persistence = IdentityStore(paths: paths)
        let first = try persistence.loadOrCreate()
        try await persistence.selectRelay(hostname: "relay.example.test")
        let after = try persistence.loadOrCreate()
        #expect(after.selfHostedRelay?.hostname == "relay.example.test")
        #expect(first.id == after.id)
        let sameKeys = first.serverKeys == after.serverKeys && first.clientKeys == after.clientKeys
        #expect(sameKeys)
        let store = try Store(paths: paths)
        try await store.saveDevice(.init(id: "peer", name: "test", clientPublicKey: "key", address: "address", pairSecret: Data([1]), build: "test"))
        await #expect(throws: RelaySelectionError.alreadyPaired) { try await persistence.selectRelay(hostname: "replacement.example.test") }
        #expect(try persistence.loadOrCreate().selfHostedRelay == after.selfHostedRelay)
    }

    /// A device that removed every pair is not stuck on its relay: set-relay moves its address
    /// to the new one and keeps its identity and keys; with a pair again, it refuses.
    @Test func withEveryPairRemovedTheRelayCanChangeAgain() async throws {
        let paths = try storeTestPaths()
        defer { removeStoreTestPaths(paths) }
        let persistence = IdentityStore(paths: paths)
        try await persistence.selectRelay(hostname: "relay.example.test")
        // An address was published on the first relay.
        try persistence.saveMigratedRelay(try #require(SelfHostedRelay(hostname: "relay.example.test")), for: persistence.loadOrCreate())
        let published = try persistence.loadOrCreate()
        #expect(published.region != nil)
        let store = try Store(paths: paths)
        try await store.saveDevice(.init(id: "peer", name: "test", clientPublicKey: "key", address: "address", pairSecret: Data([1]), build: "test"))
        await #expect(throws: RelaySelectionError.alreadyPaired) { try await persistence.selectRelay(hostname: "replacement.example.test") }
        try await store.removeDevice(id: "peer")
        try await persistence.selectRelay(hostname: "replacement.example.test")
        let moved = try persistence.loadOrCreate()
        let replacement = try #require(SelfHostedRelay(hostname: "replacement.example.test"))
        #expect(moved.selfHostedRelay == replacement && moved.region == replacement.region)
        let kept = moved.id == published.id && moved.serverKeys == published.serverKeys && moved.clientKeys == published.clientKeys
        #expect(kept)
    }

    @Test func refusesToRaceAgent() async throws {
        let paths = try storeTestPaths()
        defer { removeStoreTestPaths(paths) }
        let lock = try AgentLock(paths: paths)
        defer { withExtendedLifetime(lock) {} }
        await #expect(throws: AgentError.alreadyRunning) { try await IdentityStore(paths: paths).selectRelay(hostname: "relay.example.test") }
        #expect(!FileManager.default.fileExists(atPath: paths.identity.path))
    }

    @Test func realListenerEmbedsSelectedHostAcrossRestart() async throws {
        let paths = try storeTestPaths()
        defer { removeStoreTestPaths(paths) }
        let store = IdentityStore(paths: paths)
        let relay = try #require(SelfHostedRelay(hostname: "relay.example.invalid"))
        let other = try #require(SelfHostedRelay(hostname: "other.example.invalid"))
        try await store.selectRelay(hostname: relay.hostname)
        let key = try TailcatKeys.generate().publicKey
        var previous: String?
        for _ in 0..<2 {
            let server = try IdentityServer(persistence: store)
            try await server.rebuild(allowedClients: [key])
            let address = try #require(await server.address())
            await server.stop()
            let matches = relay.admits(address: address), mismatch = other.admits(address: address)
            #expect(matches)
            #expect(!mismatch)
            let stable = previous == nil || previous == address
            #expect(stable)
            previous = address
        }
        // Published but paired with no one, the device can still move: its next listener's
        // address names the new relay and no longer the old one.
        try await store.selectRelay(hostname: other.hostname)
        let server = try IdentityServer(persistence: store)
        try await server.rebuild(allowedClients: [key])
        let moved = try #require(await server.address())
        await server.stop()
        let onlyNew = other.admits(address: moved) && !relay.admits(address: moved)
        #expect(onlyNew)
    }

    @Test func pairingListenerEmbedsHostAndOtherRelayRefusesInvitation() async throws {
        let a = try storeTestPaths(), b = try storeTestPaths()
        defer { removeStoreTestPaths(a); removeStoreTestPaths(b) }
        let relay = try #require(SelfHostedRelay(hostname: "first.example.invalid"))
        try await IdentityStore(paths: a).selectRelay(hostname: relay.hostname)
        try await IdentityStore(paths: b).selectRelay(hostname: "second.example.invalid")
        let owner = try AgentRuntime(paths: a), other = try AgentRuntime(paths: b)
        let initiator = PairingService(runtime: owner, peers: PeerService(runtime: owner))
        let joiner = PairingService(runtime: other, peers: PeerService(runtime: other))
        var offered = try await initiator.start()
        let deadline = ContinuousClock.now + .seconds(30)
        while offered.state == .starting && .now < deadline {
            try await Task.sleep(for: .milliseconds(50)); offered = await initiator.currentStatus()
        }
        let text = try #require(offered.code)
        let code = try #require(PairingCode(text))
        let matches = relay.admits(address: code.address)
        #expect(matches)
        _ = try await joiner.join(code: text)
        var result = await joiner.currentStatus()
        while result.isActive && .now < deadline {
            try await Task.sleep(for: .milliseconds(50)); result = await joiner.currentStatus()
        }
        _ = await initiator.decline(); _ = await joiner.decline()
        #expect(result.state == .failed)
        #expect(result.error == "Both devices must use the same configured relay.")
        #expect(try await other.store.devices().isEmpty)
        await owner.stop(); await other.stop()
    }
}
