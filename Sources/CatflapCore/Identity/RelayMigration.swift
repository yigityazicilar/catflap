import Crypto
import Foundation
import Tailcat

public enum RelayMigrationError: String, Error, Sendable {
    case noPairs = "There are no paired devices to migrate. With none paired, choose the relay with set-relay."
    case unknownPeer = "No current pair matches this device ID."
    case selectFirst = "Select the new relay locally before exchanging locations."
    case invalid = "Invalid location for this peer, identity or selected relay."
    case stale = "This location is not newer than the one already imported."
    case file = "Cannot access the location file. Use a regular input file or a new output filename."
}

/// Never a pairing credential. Only the two endpoints can open this opaque file. The sender
/// and recipient are inside the authenticated region, so reflection is not a valid import.
struct RelayLocation: Codable {
    let sender: String
    let recipient: String
    let sequence: Int64
    let address: String

    private static func key(_ secret: Data) throws -> SymmetricKey {
        guard secret.count == 32 else { throw RelayMigrationError.invalid }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret),
                                      info: Data("catflap-relay-location-v1".utf8), outputByteCount: 32)
    }

    func seal(secret: Data) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(self), using: Self.key(secret)).combined
    }

    static func open(_ bytes: Data, secret: Data) throws -> Self {
        do {
            let body = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: bytes), using: key(secret))
            return try JSONDecoder().decode(Self.self, from: body)
        } catch { throw RelayMigrationError.invalid }
    }
}

public struct RelayMigration: Sendable {
    public let paths: AgentPaths
    public init(paths: AgentPaths) { self.paths = paths }

    /// All entry points exclude both the agent and other CLI writers. Do not initialize a
    /// missing identity or DB: a mistyped data directory is not a request for a new pair.
    private func withPairs<T>(_ body: (Store, DeviceIdentity, [DeviceRecord]) async throws -> T) async throws -> T {
        let lock = try AgentLock(paths: paths, settle: AgentLock.offlineSettle)
        defer { withExtendedLifetime(lock) {} }
        guard FileManager.default.fileExists(atPath: paths.database.path) else { throw RelayMigrationError.noPairs }
        let store = try Store(paths: paths)
        let peers = try await store.devices()
        guard !peers.isEmpty else { throw RelayMigrationError.noPairs }
        return try await body(store, IdentityStore(paths: paths).existingIdentity(), peers)
    }

    /// No dependency on either relay. This commits ONLY the local listener's new route.
    public func select(hostname: String) async throws {
        guard let relay = SelfHostedRelay(hostname: hostname) else { throw RelaySelectionError.invalidHostname }
        try await withPairs { _, identity, _ in
            try IdentityStore(paths: paths).saveMigratedRelay(relay, for: identity)
        }
    }

    /// Ask the normal transport to construct the current address, with the stored keys and
    /// allowlist. Do not bind an application port, reconstruct an address, or start on A.
    public func exportLocation(for peerID: String, to file: URL) async throws {
        try await withPairs { store, identity, peers in
            guard let peer = peers.first(where: { $0.id == peerID }) else { throw RelayMigrationError.unknownPeer }
            guard let relay = identity.selfHostedRelay else { throw RelayMigrationError.selectFirst }
            let server = try TailcatServer(config: .init(keys: identity.serverKeys,
                allowedClients: peers.map(\.clientPublicKey), region: relay.region))
            let info: TailcatServerInfo
            do {
                try await server.start(timeout: .seconds(30))
                info = try await server.info(timeout: .seconds(10))
            } catch { await server.close(); throw error }
            await server.close()
            guard info.publicKey == identity.serverKeys.publicKey, relay.admits(address: info.address) else {
                throw RelayMigrationError.invalid
            }
            let bytes = try await store.transaction { tx in
                let key = "relay.location.v1.issued"
                let last = try Self.counter(key, tx)
                guard last < Int64.max else { throw AgentError.storage }
                let bytes = try RelayLocation(sender: identity.id, recipient: peer.id, sequence: last + 1,
                                              address: info.address).seal(secret: peer.pairSecret)
                try Self.setCounter(last + 1, key, tx)
                return bytes
            }
            // Reserve the number before publishing. A crash may skip one, never reuse one.
            try LocationFile.publish(bytes, to: file)
        }
    }

    public func importLocation(from file: URL, for peerID: String) async throws {
        try await withPairs { store, identity, peers in
            guard let peer = peers.first(where: { $0.id == peerID }) else { throw RelayMigrationError.unknownPeer }
            guard let relay = identity.selfHostedRelay else { throw RelayMigrationError.selectFirst }
            let update = try RelayLocation.open(LocationFile.read(file), secret: peer.pairSecret)
            guard update.sender == peer.id, update.recipient == identity.id, update.sequence > 0,
                  relay.admits(address: update.address), TailcatServer.sameServer(old: peer.address, new: update.address)
            else { throw RelayMigrationError.invalid }
            try await store.transaction { tx in
                let key = "relay.location.v1.received." + peer.id
                guard try Self.counter(key, tx) < update.sequence else { throw RelayMigrationError.stale }
                // Do not upsert a device, confirm it, or rewrite any other pair column.
                try tx.execute("UPDATE devices SET address=? WHERE id=? AND address=? AND pair_secret=?",
                               bindings: [.text(update.address), .text(peer.id), .text(peer.address),
                                          .text(peer.pairSecret.base64EncodedString())])
                guard try tx.query("SELECT changes() AS n").first?["n"] == .integer(1) else {
                    throw RelayMigrationError.unknownPeer
                }
                try Self.setCounter(update.sequence, key, tx)
            }
        }
    }

    private static func counter(_ key: String, _ tx: SQLTransaction) throws -> Int64 {
        guard let row = try tx.query("SELECT value FROM settings WHERE key=?", bindings: [.text(key)]).first else { return 0 }
        guard case .integer(let n) = row["value"], n > 0 else { throw AgentError.storage }
        return n
    }

    private static func setCounter(_ n: Int64, _ key: String, _ tx: SQLTransaction) throws {
        try tx.execute("INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                       bindings: [.text(key), .integer(n)])
    }
}
