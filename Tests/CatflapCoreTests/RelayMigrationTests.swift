@testable import CatflapCore
import Crypto
import Foundation
import Tailcat
import Testing

private let originalHost = "before.example.invalid"
private let replacementHost = "after.example.invalid"

private struct Endpoint {
    let paths: AgentPaths
    let identity: DeviceIdentity
    let store: Store
    var migration: RelayMigration { RelayMigration(paths: paths) }
    var file: URL { paths.directory.appendingPathComponent("carried.location") }

    init(_ paths: AgentPaths) async throws {
        self.paths = paths
        let persistence = IdentityStore(paths: paths)
        try await persistence.selectRelay(hostname: originalHost)
        identity = try persistence.loadOrCreate()
        store = try Store(paths: paths)
    }

    func listenerAddress(allowing keys: [String]) async throws -> String {
        let server = try IdentityServer(persistence: IdentityStore(paths: paths))
        try await server.rebuild(allowedClients: keys)
        let address = try await server.address()
        await server.stop()
        return try #require(address)
    }

    func record(for peer: Endpoint) async throws -> DeviceRecord {
        let records = try await Store(paths: paths).devices()
        return try #require(records.first { $0.id == peer.identity.id })
    }
}

/// Populated pair records, not a pairing or transfer fixture. Only native address generation
/// runs. Never print test keys/addresses, including through Testing's operand expansion.
private func withPair(_ body: (Endpoint, Endpoint) async throws -> Void) async throws {
    let left = try storeTestPaths(), right = try storeTestPaths()
    defer { removeStoreTestPaths(left); removeStoreTestPaths(right) }
    let a = try await Endpoint(left), b = try await Endpoint(right)
    let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    for (local, remote) in [(a,b), (b,a)] {
        let address = try await remote.listenerAddress(allowing: [local.identity.clientKeys.publicKey])
        try await local.store.saveDevice(.init(id: remote.identity.id, name: "Desk", clientPublicKey: remote.identity.clientKeys.publicKey,
            address: address, pairSecret: secret, build: "fixture", pairedAt: Date(timeIntervalSince1970: 100), lastSentAt: Date(timeIntervalSince1970: 200)))
    }
    try await body(a, b)
}

struct RelayMigrationTests {
    @Test func missedCutoverExchangeAndRestart() async throws {
        try await withPair { a, b in
            let before = try await a.record(for: b)
            let follow = "fixture.follow.\(b.identity.id)", open = "fixture.open.\(b.identity.id)"
            // This revision has generic settings, not a Follow/Open settings UI. Preserve both
            // values and the device_state refusal/confirmation bits without interpreting them.
            try await a.store.setSetting(follow, value: "allowed")
            try await a.store.setSetting(open, value: "refused")
            try await a.store.execute("INSERT INTO device_state(device_id,peer_state,confirmed,changed_at) VALUES(?, 'wrong_device',0,250)", bindings: [.text(b.identity.id)])
            let history = HistoryRecord(deviceID: b.identity.id, direction: "received", kind: "file", size: 11, status: "complete")
            try await a.store.saveHistory(history)

            // B is absent. A changes its listener; nobody may dial B via the old map.
            try await a.migration.select(hostname: replacementHost)
            let relay = try #require(SelfHostedRelay(hostname: replacementHost))
            #expect(throws: TailcatError.self) { _ = try TailcatClient(address: before.address, key: a.identity.clientKeys, relay: relay) }
            try await a.migration.exportLocation(for: b.identity.id, to: a.file)
            await #expect(throws: RelayMigrationError.invalid) { try await b.migration.importLocation(from: a.file, for: a.identity.id) }
            try await b.migration.select(hostname: replacementHost)
            try await b.migration.importLocation(from: a.file, for: a.identity.id)
            try await b.migration.exportLocation(for: a.identity.id, to: b.file)
            try await a.migration.importLocation(from: b.file, for: b.identity.id)

            for (local, remote) in [(a,b), (b,a)] {
                let restored = try IdentityStore(paths: local.paths).loadOrCreate()
                let keysUnchanged = restored.serverKeys == local.identity.serverKeys && restored.clientKeys == local.identity.clientKeys
                #expect(keysUnchanged && restored.id == local.identity.id)
                #expect(restored.selfHostedRelay == relay)
                let remoteRecord = try await remote.record(for: local)
                let restarted = try AgentRuntime(paths: local.paths)
                try await restarted.start()
                let permanent = try await restarted.identityServer.address()
                await restarted.stop()
                let sameRoute = remoteRecord.address == permanent && relay.admits(address: remoteRecord.address)
                #expect(sameRoute)
            }
            let reopened = try Store(paths: a.paths), after = try await a.record(for: b)
            let onlyAddressChanged = before.address != after.address && before.id == after.id && before.name == after.name &&
                before.clientPublicKey == after.clientPublicKey && before.pairSecret == after.pairSecret && before.build == after.build &&
                before.pairedAt == after.pairedAt && before.lastSentAt == after.lastSentAt
            #expect(onlyAddressChanged)
            #expect(try await reopened.devices().count == 1)
            #expect(try await reopened.history().map(\.id) == [history.id])
            #expect(try await reopened.setting(follow) == "allowed")
            #expect(try await reopened.setting(open) == "refused")
            let states = try await reopened.query("SELECT peer_state,confirmed FROM device_state WHERE device_id=?", bindings: [.text(b.identity.id)])
            #expect(states == [["peer_state": .text("wrong_device"), "confirmed": .integer(0)]])
            await #expect(throws: RelaySelectionError.alreadyPaired) { try await IdentityStore(paths: a.paths).selectRelay(hostname: originalHost) }
        }
    }

    @Test func rejectsTamperWrongIdentityReplayAndUnpairedPeer() async throws {
        try await withPair { a, b in
            try await a.migration.select(hostname: replacementHost)
            try await b.migration.select(hostname: replacementHost)
            let old = try await b.record(for: a)
            try await a.migration.exportLocation(for: b.identity.id, to: a.file)
            let first = try Data(contentsOf: a.file)
            let latest = a.paths.directory.appendingPathComponent("newer.location")
            try await a.migration.exportLocation(for: b.identity.id, to: latest)
            let bogus = b.paths.directory.appendingPathComponent("bad.location")
            var damaged = first; damaged[damaged.startIndex] ^= 1
            try damaged.write(to: bogus)
            await #expect(throws: RelayMigrationError.invalid) { try await b.migration.importLocation(from: bogus, for: a.identity.id) }
            // Even a correct pair key cannot reflect an export or replace the pinned server.
            await #expect(throws: RelayMigrationError.invalid) { try await a.migration.importLocation(from: a.file, for: b.identity.id) }
            let otherAddress = try await b.listenerAddress(allowing: [a.identity.clientKeys.publicKey])
            let correctAddress = try await a.listenerAddress(allowing: [b.identity.clientKeys.publicKey])
            for (sender, recipient, address, key) in [
                (a.identity.id, b.identity.id, otherAddress, old.pairSecret),
                (a.identity.id, b.identity.id, "malformed", old.pairSecret),
                (UUID().uuidString, b.identity.id, correctAddress, old.pairSecret),
                (a.identity.id, UUID().uuidString, correctAddress, old.pairSecret),
                (a.identity.id, b.identity.id, correctAddress, Data(repeating: 55, count: 32))
            ] {
                let message = RelayLocation(sender: sender, recipient: recipient, sequence: 500, address: address)
                try message.seal(secret: key).write(to: bogus)
                await #expect(throws: RelayMigrationError.invalid) { try await b.migration.importLocation(from: bogus, for: a.identity.id) }
            }
            let stillOld = try await b.record(for: a).address == old.address
            #expect(stillOld)
            try await b.migration.importLocation(from: latest, for: a.identity.id)
            for stale in [a.file, latest] {
                await #expect(throws: RelayMigrationError.stale) { try await b.migration.importLocation(from: stale, for: a.identity.id) }
            }
            try await b.store.removeDevice(id: a.identity.id)
            await #expect(throws: RelayMigrationError.noPairs) { try await b.migration.importLocation(from: latest, for: a.identity.id) }
            #expect(try await b.store.devices().isEmpty)
        }
    }

    @Test func failedCommitKeepsAddressAndDoesNotConsumeExport() async throws {
        try await withPair { a, b in
            let before = try await b.record(for: a)
            try await a.migration.select(hostname: replacementHost)
            try await a.migration.exportLocation(for: b.identity.id, to: a.file)
            try await b.migration.select(hostname: replacementHost)
            // Fail the second write after the address update, in the actual transaction.
            try await b.store.execute("CREATE TRIGGER fail_marker BEFORE INSERT ON settings BEGIN SELECT RAISE(ABORT,'test'); END")
            await #expect(throws: AgentError.storage) { try await b.migration.importLocation(from: a.file, for: a.identity.id) }
            let unchanged = try await b.record(for: a).address == before.address
            #expect(unchanged)
            try await b.store.execute("DROP TRIGGER fail_marker")
            try await b.migration.importLocation(from: a.file, for: a.identity.id)
            let advanced = try await b.record(for: a).address != before.address
            #expect(advanced)
        }
    }

    @Test func allOperationsRequireStoppedAgentAndExistingIdentity() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        let m = RelayMigration(paths: paths), file = paths.directory.appendingPathComponent("absent")
        do {
            let lock = try AgentLock(paths: paths); defer { withExtendedLifetime(lock) {} }
            await #expect(throws: AgentError.alreadyRunning) { try await m.select(hostname: replacementHost) }
            await #expect(throws: AgentError.alreadyRunning) { try await m.exportLocation(for: "unpaired", to: file) }
            await #expect(throws: AgentError.alreadyRunning) { try await m.importLocation(from: file, for: "unpaired") }
        }
        await #expect(throws: RelaySelectionError.invalidHostname) { try await m.select(hostname: "https://relay.invalid") }
        await #expect(throws: RelayMigrationError.noPairs) { try await m.select(hostname: replacementHost) }
        #expect(!FileManager.default.fileExists(atPath: paths.database.path))
        let store = try Store(paths: paths)
        try await store.saveDevice(.init(id: "orphan", name: "test", clientPublicKey: "key", address: "unused", pairSecret: Data(), build: "test"))
        await #expect(throws: AgentError.identity) { try await m.select(hostname: replacementHost) }
        #expect(!FileManager.default.fileExists(atPath: paths.identity.path))
        #expect(try !IdentityStore(paths: paths).hasStoredKeys())
    }

    #if os(Linux) // No cross-executable Keychain assumptions on macOS.
    @Test func commandLineRoundTripAndFileBoundaries() async throws {
        try await withPair { a, b in
            for (local, peer) in [(a,b), (b,a)] {
                let cli = ["migrate-relay", "select", "--data-dir", local.paths.directory.path]
                let selected = try await runCatflap(cli + [replacementHost]); try #require(selected.status == 0)
                let exported = try await runCatflap(["migrate-relay", "export", "--data-dir", local.paths.directory.path, peer.identity.id, local.file.path]); try #require(exported.status == 0)
                let mode = try FileManager.default.attributesOfItem(atPath: local.file.path)[.posixPermissions] as? NSNumber
                #expect(mode?.intValue == 0o600)
                let saved = try Data(contentsOf: local.file)
                await #expect(throws: RelayMigrationError.file) { try await local.migration.exportLocation(for: peer.identity.id, to: local.file) }
                let unchanged = try Data(contentsOf: local.file) == saved
                #expect(unchanged)
            }
            for (local, peer) in [(a,b), (b,a)] {
                let args = ["migrate-relay", "import", "--data-dir", local.paths.directory.path, peer.identity.id, peer.file.path]
                let accepted = try await runCatflap(args); #expect(accepted.status == 0)
                let replay = try await runCatflap(args)
                let refused = replay.status != 0 && replay.error == RelayMigrationError.stale.rawValue + "\n"
                #expect(refused)
            }
            let link = b.paths.directory.appendingPathComponent("linked")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a.file)
            await #expect(throws: RelayMigrationError.file) { try await b.migration.importLocation(from: link, for: a.identity.id) }
            let large = b.paths.directory.appendingPathComponent("oversize")
            try Data(repeating: 0, count: 65537).write(to: large)
            await #expect(throws: RelayMigrationError.file) { try await b.migration.importLocation(from: large, for: a.identity.id) }
        }
    }
    #endif
}
