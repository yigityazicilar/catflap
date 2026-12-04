@testable import CatflapCore
import Foundation
import Tailcat
import Testing

// Never pass codes, key strings, private storage bytes or full statuses to assertion printers.
struct ManagedPairingTests {
    @Test func enrollmentIsExplicitLockedAndPreservesPermanentIdentity() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        let store = IdentityStore(paths: paths)
        #expect(throws: AgentError.identity) { _ = try store.relayPublicKeys(enrollPairing: true) }
        let first = try store.loadOrCreate()
        #expect(throws: PairingError.relayRequired) { _ = try store.relayPublicKeys(enrollPairing: true) }
        try await store.selectRelay(hostname: "managed.test")
        let old = try store.relayPublicKeys()
        let legacyShape = Set(old.keys) == ["server", "client"]
        #expect(legacyShape)
        do {
            let lock = try AgentLock(paths: paths); defer { withExtendedLifetime(lock) {} }
            #expect(throws: AgentError.alreadyRunning) { _ = try store.relayPublicKeys(enrollPairing: true) }
        }
        let enrolled = try store.relayPublicKeys(enrollPairing: true)
        let reopened = try store.existingIdentity()
        let preserved = first.id == reopened.id && first.serverKeys == reopened.serverKeys && first.clientKeys == reopened.clientKeys
        let repeatable = try enrolled == store.relayPublicKeys(enrollPairing: true) && enrolled == store.relayPublicKeys()
        let onlyPublic = Set(enrolled.keys) == ["server", "client", "pairing"] && Set(enrolled.values).count == 3
            && enrolled.values.allSatisfy(ManagedPairingNode.isPublicKey)
        #expect(preserved && repeatable && onlyPublic)
        try FileManager.default.removeItem(at: paths.identity)
        #expect(throws: AgentError.identity) { _ = try store.loadOrCreate() }
        #expect(throws: AgentError.identity) { _ = try store.relayPublicKeys(enrollPairing: true) }
        #expect(try store.hasStoredKeys())
    }

    @Test func managedOfferHasFreshPSKAndNoClientCredential() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        let store = IdentityStore(paths: paths)
        try await store.selectRelay(hostname: "managed.test")
        let recipient = try TailcatKeys.generate(), old = try store.existingIdentity()
        #expect(throws: PairingError.managedRequired) { _ = try PairingOffer(identity: old, recipient: recipient.publicKey) }
        _ = try store.relayPublicKeys(enrollPairing: true)
        let identity = try store.existingIdentity()
        #expect(throws: PairingError.managedRequired) { _ = try PairingOffer(identity: identity, recipient: nil) }
        for invalid in ["", recipient.privateKey, identity.serverKeys.publicKey, identity.clientKeys.publicKey,
                        identity.pairingNode?.publicKey ?? ""] {
            // Do not let a failing case disclose a supplied invalid value.
            var rejected = false
            do { _ = try PairingOffer(identity: identity, recipient: invalid) }
            catch PairingError.invalidRecipient { rejected = true }
            #expect(rejected)
        }
        let offer = try PairingOffer(identity: identity, recipient: recipient.publicKey)
        let first = try offer.serverKeys(), second = try offer.serverKeys()
        let dedicated = first.privateKey == second.privateKey && first.publicKey == identity.pairingNode?.publicKey
            && ![identity.serverKeys.publicKey, identity.clientKeys.publicKey].contains(first.publicKey)
        let fresh = first.presharedKey != second.presharedKey && !first.presharedKey.isEmpty
        #expect(dedicated && fresh)
        let code = offer.code(address: "address-placeholder"), decoded = ManagedPairingCode(code)
        let publicOnly = code == ManagedPairingCode.prefix + recipient.publicKey + "." + Data("address-placeholder".utf8).base64EncodedString()
            && decoded?.address == "address-placeholder" && offer.allowedClient == decoded?.recipient
            && PairingCode(code) == nil && ManagedPairingCode(PairingCode(address: "a", clientKey: "k").encoded) == nil
        #expect(publicOnly)
    }

    @Test func issuedManagedInvitationExpiresWithoutPairing() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        let identity = IdentityStore(paths: paths)
        try await identity.selectRelay(hostname: "relay.invalid")
        _ = try identity.relayPublicKeys(enrollPairing: true)
        let runtime = try AgentRuntime(paths: paths)
        var configuration = PairingConfiguration()
        // The lifetime starts before the managed server does, which on a loaded CI runner can
        // take several seconds; it must outlast that startup, or the code expires unpublished.
        configuration.codeLifetime = .seconds(12)
        let service = PairingService(runtime: runtime, peers: PeerService(runtime: runtime), configuration: configuration)
        let recipient = try TailcatKeys.generate().publicKey
        var state = try await service.start(recipient: recipient)
        let cutoff = ContinuousClock.now + .seconds(40)
        while state.state == .starting && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(50)); state = await service.currentStatus()
        }
        // Assert publication before expiry so a failed server startup cannot pass the test.
        let issued = state.state == .waiting && state.code.flatMap(ManagedPairingCode.init)?.recipient == recipient
        #expect(issued, "state \(state.state), error \(state.error ?? "none")")
        while state.isActive && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(100)); state = await service.currentStatus()
        }
        let expired = state.state == .failed && state.error == "The pairing code expired." && state.code == nil
        #expect(expired)
        await #expect(throws: PairingError.nothingToConfirm) { _ = try await service.confirm() }
        #expect(try await runtime.store.devices().isEmpty)
        _ = await service.decline()
    }

    /// A decline answers while the managed tunnel is still closing, and a new invitation is
    /// refused with what is actually happening until that close finishes.
    @Test(.timeLimit(.minutes(1))) func slowManagedCloseKeepsTheFenceWithoutBlockingStatusOrDecline() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        let identity = IdentityStore(paths: paths)
        try await identity.selectRelay(hostname: "relay.invalid")
        _ = try identity.relayPublicKeys(enrollPairing: true)
        let runtime = try AgentRuntime(paths: paths)
        let service = PairingService(runtime: runtime, peers: PeerService(runtime: runtime))
        let recipient = try TailcatKeys.generate().publicKey
        let close = FollowProofLatch()
        await service.setBeforeManagedCloseForTesting { await close.pauseOnce() }
        var state = try await service.start(recipient: recipient)
        let cutoff = ContinuousClock.now + .seconds(15)
        while state.state == .starting && ContinuousClock.now < cutoff {
            try await Task.sleep(for: .milliseconds(50)); state = await service.currentStatus()
        }
        #expect(state.state == .waiting)
        // Returns before the held close does: neither waits for it.
        let declined = await service.decline()
        #expect(declined.state == .failed)
        await close.entered.wait()
        #expect(await service.currentStatus().state == .failed)
        func refusal() async -> PairingError? {
            do { _ = try await service.start(recipient: recipient); return nil } catch { return error as? PairingError }
        }
        #expect(await refusal() == .closing)
        #expect(PairingError.closing.errorDescription?.contains("Decline") == false)
        await close.released.fire()
        let released = ContinuousClock.now + .seconds(15)
        while await service.managedTunnelInUseForTesting() && ContinuousClock.now < released {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await !service.managedTunnelInUseForTesting())
    }

    @Test func rejectsWrongModeRecipientOrRelayBeforeDialing() async throws {
        let a = try storeTestPaths(), b = try storeTestPaths(); defer { removeStoreTestPaths(a); removeStoreTestPaths(b) }
        let sa = IdentityStore(paths: a), sb = IdentityStore(paths: b)
        try await sa.selectRelay(hostname: "first.invalid")
        try await sb.selectRelay(hostname: "second.invalid")
        let registered = try sb.relayPublicKeys(enrollPairing: true)
        guard let recipient = registered["pairing"] else { throw AgentError.identity }
        let owner = try AgentRuntime(paths: a), other = try AgentRuntime(paths: b)
        let legacy = PairingService(runtime: owner, peers: PeerService(runtime: owner))
        let managed = PairingService(runtime: other, peers: PeerService(runtime: other))
        let server = try TailcatServer(config: .init(keys: .generate(), allowedClients: [recipient],
                                                   region: SelfHostedRelay(hostname: "first.invalid")?.region))
        do {
            try await server.start(timeout: .seconds(5))
            let address = try await server.info(timeout: .seconds(5)).address
            let invite = ManagedPairingCode(address: address, recipient: recipient).encoded
            let wrong = ManagedPairingCode(address: address, recipient: try TailcatKeys.generate().publicKey).encoded
            // Use a helper so no expanded macro arguments include an invitation.
            func refused(_ service: PairingService, _ code: String, _ expected: PairingError) async throws -> Bool {
                do { _ = try await service.join(code: code); return false } catch let error as PairingError { return error == expected }
            }
            let wrongMode = try await refused(legacy, invite, .invalidCode)
            let wrongHost = try await refused(managed, invite, .invalidCode)
            let wrongTarget = try await refused(managed, wrong, .invalidRecipient)
            let bearer = try await refused(managed, PairingCode(address: address, clientKey: "not-used").encoded, .managedRequired)
            #expect(wrongMode && wrongHost && wrongTarget && bearer)
            #expect(await managed.currentStatus().state == .idle)
            #expect(try await other.store.devices().isEmpty)
        } catch { await server.close(); throw error }
        await server.close()
    }
}
