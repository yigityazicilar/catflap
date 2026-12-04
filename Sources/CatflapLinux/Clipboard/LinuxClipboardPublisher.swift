import CGtk
import CAdwaita
import CDataControl
import CX11
import CatflapCore
import Foundation

/// One agent-owned publisher shared by remote Follow and local Copy. All native
/// state, timers and callbacks live on the existing joined GTK owner thread.
final class LinuxClipboardPublisher: @unchecked Sendable {
    private let loop: GtkLoop
    private var connection: OpaquePointer?
    /// The GLib watch on the connection's descriptor, and a timer armed only while native
    /// work is due without input (pipe writes, transfer deadlines, events XCB queued).
    private var watch: UInt32 = 0
    private var timer: UInt32 = 0
    private var lost = false
    private let onFailure: (() -> Void)?
    private var retired: Set<UUID> = []
    private var fallbackLifetime: UUID?
    private var fallbackProvider: UnsafeMutablePointer<GdkContentProvider>?
    private var closed = false
    private var stoppedStats: [String: Int] = [:]
    // Optional weak-finalization observer for isolated native lifetime checks. It must
    // not retain providers; production leaves it nil and follows the identical path.
    private let observeGDKProvider: ((UnsafeMutablePointer<GdkContentProvider>) -> Void)?
    private let makeGDKBytes: ((Data) -> OpaquePointer?)?
    let backend: String
    let openStatus: Int32

    // An explicit named connection also permits confined capability probes without
    // mutating process environment after GTK starts. Production uses the current name.
    /// `onFailure` runs once, on GTK, when an open native connection is lost.
    init(loop: GtkLoop, waylandDisplayName: String? = nil,
         observeGDKProvider: ((UnsafeMutablePointer<GdkContentProvider>) -> Void)? = nil,
         makeGDKBytes: ((Data) -> OpaquePointer?)? = nil,
         onFailure: (() -> Void)? = nil) {
        precondition(loop.isCurrent)
        self.loop = loop
        self.onFailure = onFailure
        self.observeGDKProvider = observeGDKProvider
        self.makeGDKBytes = makeGDKBytes
        var status: Int32 = 0
        if X11Connection.gdkIsX11 {
            connection = X11ClipboardPublisher.open(status: &status)
            backend = "x11"
        } else if DesktopSession.current == .wayland {
            connection = WaylandClipboardPublisher.open(status: &status, displayName: waylandDisplayName)
            backend = connection == nil && status == 0 ? "gdk-unprotected-only" : "wayland"
        } else { backend = "unavailable" }
        openStatus = status
        if let connection {
            let box = Unmanaged.passRetained(WeakPublisher(self)).toOpaque()
            watch = g_unix_fd_add_full(G_PRIORITY_DEFAULT, cf_pub_descriptor(connection), GIOCondition(rawValue: G_IO_IN.rawValue | G_IO_HUP.rawValue | G_IO_ERR.rawValue), { _, condition, data in
                guard let data, let publisher = Unmanaged<WeakPublisher>.fromOpaque(data).takeUnretainedValue().publisher else { return 0 }
                publisher.readable(condition)
                return 1
            }, box, { data in if let data { Unmanaged<WeakPublisher>.fromOpaque(data).release() } })
            // Opening read replies; events XCB queued meanwhile do not wake the watch.
            dispatch()
        }
    }
    private func readable(_ condition: GIOCondition) {
        dispatch()
        // A hung-up descriptor stays readable: never keep watching it.
        if condition.rawValue & (G_IO_HUP.rawValue | G_IO_ERR.rawValue) != 0 { lost = true; settle() }
    }
    private func dispatch() {
        precondition(loop.isCurrent)
        guard !closed, let connection else { return }
        cf_pub_poll(connection)
        settle()
    }
    /// Re-arms the timer for the publisher's next due work, or, on a lost connection, stops
    /// both sources and reports the loss once.
    private func settle() {
        guard !closed, let connection else { return }
        if timer != 0 { GLib.cancel(timer); timer = 0 }
        if lost || cf_pub_snapshot(connection).failed != 0 {
            let first = watch != 0
            if watch != 0 { GLib.cancel(watch); watch = 0 }
            lost = true
            if first { onFailure?() }
            return
        }
        let next = cf_pub_next_wakeup(connection)
        if next >= 0 {
            timer = GLib.timeout(milliseconds: Int(next)) { [weak self] in
                guard let self else { return }
                timer = 0
                dispatch()
            }
        }
    }
    /// What `catflap status` reports as `clipboard_publish`: `active` (native, protected
    /// offers), `fallback` (GDK only, ordinary Copy), `unsupported` or `failed`.
    var status: String {
        precondition(loop.isCurrent)
        if connection != nil { return lost ? "failed" : "active" }
        if openStatus < 0 { return "failed" }
        return backend == "gdk-unprotected-only" ? "fallback" : "unsupported"
    }
    func publish(_ offer: LinuxClipboardOffer, lease: FollowEffectLease) throws -> FollowEffectResult {
        precondition(loop.isCurrent)
        guard !closed, !retired.contains(lease.lifetimeID) else { return .rejected }
        guard let connection else {
            // A compositor without data-control can still accept ordinary GDK Copy.
            // Never strip the required legacy marker or fall back after a native failure.
            guard backend == "gdk-unprotected-only", openStatus == 0,
                  !offer.representations.contains(where: { $0.1 == ClipboardWriter.secretMarker }) else { throw LinuxFollowFailure.failed }
            return try offer.publishGDK(lease: lease, observe: observeGDKProvider, makeBytes: makeGDKBytes, didCommit: { [self] provider in
                if let fallbackProvider { g_object_unref(UnsafeMutableRawPointer(fallbackProvider)) }
                fallbackProvider = provider
                _ = g_object_ref(UnsafeMutableRawPointer(provider))
                fallbackLifetime = lease.lifetimeID
            })
        }
        guard let prepared = cf_pub_offer_create(connection, lease.lifetimeID.uuidString) else { throw LinuxFollowFailure.failed }
        defer { cf_pub_offer_discard(prepared) }
        for (data, target) in offer.representations {
            let added = data.withUnsafeBytes { bytes in
                cf_pub_offer_add(prepared, target, bytes.bindMemory(to: UInt8.self).baseAddress, data.count)
            }
            guard added == 1 else { throw LinuxFollowFailure.failed }
        }
        // Preparing and committing wait for X11 replies; events read meanwhile stay queued.
        defer { dispatchSoon() }
        guard cf_pub_offer_prepare(prepared) == 1 else { throw LinuxFollowFailure.failed }
        // Native preparation and GTK hopping have finished. No queue/task lies between
        // lease consumption and the actual native selection ownership submission.
        return try lease.commit {
            switch cf_pub_offer_commit(prepared) {
            case 1: break
            case 0: throw LinuxFollowFailure.failed
            default: throw LinuxFollowFailure.partialOrUncertain
            }
        }
    }
    func retire(_ lifetime: UUID) {
        precondition(loop.isCurrent)
        retired.insert(lifetime)
        if let connection { cf_pub_retire(connection, lifetime.uuidString); settle() }
        if fallbackLifetime == lifetime { releaseFallback() }
    }
    /// Polls from the GTK loop rather than inside the caller's native call sequence.
    private func dispatchSoon() {
        guard !closed, connection != nil, !lost else { return }
        if timer != 0 { GLib.cancel(timer) }
        timer = GLib.timeout(milliseconds: 0) { [weak self] in
            guard let self else { return }
            timer = 0
            dispatch()
        }
    }
    private func releaseFallback() {
        if let provider = fallbackProvider {
            if let display = gdk_display_get_default(), let clipboard = gdk_display_get_clipboard(display),
               gdk_clipboard_get_content(clipboard) == provider {
                _ = gdk_clipboard_set_content(clipboard, nil)
            }
            g_object_unref(UnsafeMutableRawPointer(provider))
        }
        fallbackProvider = nil; fallbackLifetime = nil
    }
    func close() {
        precondition(loop.isCurrent)
        guard !closed else { return }
        closed = true
        if timer != 0 { GLib.cancel(timer); timer = 0 }
        if watch != 0 { GLib.cancel(watch); watch = 0 }
        releaseFallback()
        if let connection {
            cf_pub_retire(connection, nil)
            stoppedStats = nativeStats(connection)
            cf_pub_close(connection)
            self.connection = nil
        }
    }
    private func nativeStats(_ connection: OpaquePointer) -> [String: Int] {
        let s = cf_pub_snapshot(connection)
        return ["submitted": Int(s.submitted), "started": Int(s.started), "completed": Int(s.completed),
                "earlyClosed": Int(s.early_closed), "timedOut": Int(s.timed_out), "cancelled": Int(s.cancelled),
                "offers": Int(s.offers), "transfers": Int(s.transfers), "fds": Int(s.fds),
                "failed": Int(s.failed), "disconnected": Int(s.disconnected), "incrStarted": Int(s.incr_started),
                "protocolErrors": Int(s.protocol_errors)]
    }
    var snapshot: [String: Int] {
        precondition(loop.isCurrent)
        var result = connection.map(nativeStats) ?? stoppedStats
        result["closed"] = closed ? 1 : 0; result["timer"] = timer == 0 ? 0 : 1; result["watch"] = watch == 0 ? 0 : 1
        result["fallbackOffers"] = fallbackProvider == nil ? 0 : 1
        return result
    }
    /// The owned connection's descriptor, used by isolated disconnect fault tests.
    var descriptor: Int32 { precondition(loop.isCurrent); return connection.map(cf_pub_descriptor) ?? -1 }
}

/// The descriptor watch's context: it must not keep a closed publisher alive.
private final class WeakPublisher {
    weak var publisher: LinuxClipboardPublisher?
    init(_ publisher: LinuxClipboardPublisher) { self.publisher = publisher }
}
