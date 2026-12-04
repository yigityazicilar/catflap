import Foundation

/// Rejected means the terminal closure was not invoked. Committed means it returned;
/// it does not promise later OS visibility or rollback of an already submitted action.
public enum FollowEffectResult: Sendable, Equatable { case rejected, committed }

/// Immutable capability issued only by FollowService's authority. Copies share one use.
/// Finish preparation and executor hops BEFORE commit. The closure must perform the
/// terminal handoff synchronously: no Task, queue, deferred launch or authority re-entry.
public struct FollowEffectLease: Sendable {
    private let authority: FollowEffectAuthority
    private let ticket: FollowEffectTicket
    public let lifetimeID: UUID
    fileprivate init(authority: FollowEffectAuthority, ticket: FollowEffectTicket) {
        self.authority = authority; self.ticket = ticket
        self.lifetimeID = ticket.stamps.compactMap { stamp in
            if case .lifetime = stamp.0 { return stamp.1.flatMap(UUID.init(uuidString:)) }; return nil
        }.first ?? UUID()
    }
    /// A thrown native error consumes the lease too. It cannot undo partial native work.
    public func commit(_ effect: () throws -> Void) rethrows -> FollowEffectResult {
        try authority.consume(ticket, effect)
    }
}

fileprivate final class FollowEffectTicket: @unchecked Sendable {
    let stamps: [(FollowEffectAuthority.Scope, String?)]
    let sequence: UInt64?
    let deadline: Date?
    let clock: any TransferClock
    // Accessed only while the issuing authority's lock is held.
    var consumed = false
    init(stamps: [(FollowEffectAuthority.Scope, String?)], sequence: UInt64?,
         deadline: Date?, clock: any TransferClock) {
        self.stamps = stamps; self.sequence = sequence; self.deadline = deadline; self.clock = clock
    }
}

/// Sole authorization owner. All invalidation and terminal invocation share this lock.
/// Only FollowService can reach its instance; adapters receive no issuer or mutator.
final class FollowEffectAuthority: @unchecked Sendable {
    enum Scope: Hashable, Sendable {
        case lifetime, localAdmission, permission(String), arrival(String), prompt(String), openPolicy(String), openArrival(String), consent(String)
    }
    private let lock = NSLock()
    private var versions: [Scope: String] = [:]
    private var revokedDevices: Set<String> = []
    func deviceEpoch(_ id: String) -> String? { lock.withLock { versions[.consent(id)] } }
    func deviceIsRevoked(_ id: String) -> Bool { lock.withLock { revokedDevices.contains(id) } }
    func deviceIsCurrent(_ id: String, epoch: String?) -> Bool {
        lock.withLock { !revokedDevices.contains(id) && versions[.consent(id)] == epoch }
    }
    func revokeDevice(_ id: String) {
        lock.withLock {
            revokedDevices.insert(id)
            versions[.consent(id)] = UUID().uuidString
        }
    }
    func pairDevice(_ id: String) {
        lock.withLock {
            // A new epoch never revives a pre-unpair lease or asynchronous operation.
            versions[.consent(id)] = UUID().uuidString
            revokedDevices.remove(id)
        }
    }
    // Terminal presentation state belongs to this authority, not callback completion.
    // Entries are retired with their pending question or adapter lifetime.
    private var presented: Set<String> = []
    private var newestEligible: UInt64 = 0
    private var ingress: UInt64 = 0
    func nextSequence() -> UInt64 { lock.withLock { ingress += 1; return ingress } }
    func localCopy(clock: any TransferClock) -> FollowEffectLease {
        lock.withLock {
            ingress += 1
            newestEligible = ingress
            return FollowEffectLease(authority: self, ticket: FollowEffectTicket(
                stamps: [(.lifetime, versions[.lifetime]), (.localAdmission, "enabled")], sequence: ingress,
                deadline: nil, clock: clock))
        }
    }
    func set(_ scope: Scope, _ value: String?) {
        lock.withLock {
            versions[scope] = value
            if case .prompt(let key) = scope { presented.remove(key) }
            if case .lifetime = scope { presented.removeAll() }
        }
    }
    /// Fence queued presentation without retiring a still-live question. A settings
    /// write may fail, leaving its already shown question pending and replaceable.
    func invalidatePrompt(_ key: String) {
        lock.withLock { versions[.prompt(key)] = nil }
    }
    /// Atomically inherit a committed Follow presentation AND fence its old generation.
    /// A commit that wins this lock is preserved; one that loses cannot present later.
    func replacePrompt(_ key: String, generation: String, preservingPresentation: Bool) -> Bool {
        lock.withLock {
            let wasPresented = preservingPresentation && presented.contains(key)
            versions[.prompt(key)] = generation
            if !wasPresented { presented.remove(key) }
            return wasPresented
        }
    }
    func eligible(_ sequence: UInt64) { lock.withLock { newestEligible = max(newestEligible, sequence) } }
    func lease(lifetime: UUID, stamps: [(Scope, String?)], sequence: UInt64? = nil,
               deadline: Date? = nil, clock: any TransferClock) -> FollowEffectLease {
        lock.withLock {
            let devices = Set(stamps.compactMap { scope, _ -> String? in
                switch scope {
                case .permission(let id), .arrival(let id), .openPolicy(let id), .openArrival(let id): return id
                case .prompt(let key): return key.firstIndex(of: "/").map { String(key[key.index(after: $0)...]) }
                default: return nil
                }
            })
            let consent = devices.map { (Scope.consent($0), versions[.consent($0)]) }
            return FollowEffectLease(authority: self, ticket: FollowEffectTicket(
                stamps: [(.lifetime, lifetime.uuidString)] + stamps + consent,
                sequence: sequence, deadline: deadline, clock: clock))
        }
    }
    fileprivate func consume(_ ticket: FollowEffectTicket, _ effect: () throws -> Void) rethrows -> FollowEffectResult {
        try lock.withLock {
            guard !ticket.consumed else { return .rejected }
            ticket.consumed = true
            guard ticket.stamps.allSatisfy({ stamp in
                if case .consent(let id) = stamp.0, revokedDevices.contains(id) { return false }
                return versions[stamp.0] == stamp.1
            }),
                  ticket.sequence.map({ $0 == newestEligible }) ?? true,
                  ticket.deadline.map({ $0 > ticket.clock.now() }) ?? true else { return .rejected }
            let prompts = ticket.stamps.compactMap { stamp -> String? in
                if case .prompt(let key) = stamp.0 { return key }; return nil
            }
            guard prompts.allSatisfy({ !presented.contains($0) }) else { return .rejected }
            try effect()
            presented.formUnion(prompts)
            return .committed
        }
    }
}
