import CGtk
import CAdwaita
import CDataControl
import Foundation
import Glibc
import Testing
@testable import CatflapCore
@testable import CatflapLinux

private final class PublisherFallbackWindow: @unchecked Sendable {
    let loop: GtkLoop
    let window: UnsafeMutablePointer<GtkWindow>
    var keyObserved = false
    init(loop: GtkLoop) {
        precondition(loop.isCurrent)
        self.loop = loop
        window = UnsafeMutableRawPointer(gtk_window_new()!).assumingMemoryBound(to: GtkWindow.self)
        gtk_window_set_default_size(window, 120, 80)
        let keys = gtk_event_controller_key_new()!
        let callback: @convention(c) (OpaquePointer?, UInt32, UInt32, GdkModifierType, UnsafeMutableRawPointer?) -> gboolean = { _, _, _, _, data in
            guard let data else { return 0 }
            Unmanaged<PublisherFallbackWindow>.fromOpaque(data).takeUnretainedValue().keyObserved = true
            return 1
        }
        g_signal_connect_data(UnsafeMutableRawPointer(keys), "key-pressed", unsafeBitCast(callback, to: GCallback.self), Unmanaged.passUnretained(self).toOpaque(), nil, GConnectFlags(rawValue: 0))
        gtk_widget_add_controller(UnsafeMutableRawPointer(window).assumingMemoryBound(to: GtkWidget.self), keys)
        gtk_window_present(window)
    }
    var active: Bool { precondition(loop.isCurrent); return gtk_window_is_active(window) != 0 }
    func close() { precondition(loop.isCurrent); gtk_window_destroy(window) }
}

private final class GDKFinalizationWitness: @unchecked Sendable {
    private let lock = NSLock()
    private var created = 0
    private var finalized = 0
    private var buffers = 0
    private var freedBuffers = 0
    private final class Buffer {
        let memory: UnsafeMutableRawPointer
        let witness: GDKFinalizationWitness
        init(_ data: Data, _ witness: GDKFinalizationWitness) {
            self.witness = witness
            memory = .allocate(byteCount: max(1, data.count), alignment: 1)
            data.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress { memory.copyMemory(from: base, byteCount: data.count) }
            }
        }
        deinit { memory.deallocate(); witness.lock.withLock { witness.freedBuffers += 1 } }
    }
    func makeBytes(_ data: Data) -> OpaquePointer? {
        let buffer = Buffer(data, self)
        lock.withLock { buffers += 1 }
        return g_bytes_new_with_free_func(buffer.memory, gsize(data.count), { context in
            if let context { Unmanaged<Buffer>.fromOpaque(context).release() }
        }, Unmanaged.passRetained(buffer).toOpaque())
    }
    func observe(_ provider: UnsafeMutablePointer<GdkContentProvider>) {
        lock.withLock { created += 1 }
        g_object_weak_ref(UnsafeMutableRawPointer(provider).assumingMemoryBound(to: GObject.self), { data, _ in
            guard let data else { return }
            let witness = Unmanaged<GDKFinalizationWitness>.fromOpaque(data).takeRetainedValue()
            witness.lock.withLock { witness.finalized += 1 }
        }, Unmanaged.passRetained(self).toOpaque())
    }
    var counts: [String: Int] { lock.withLock { ["created": created, "finalized": finalized, "buffers": buffers, "freedBuffers": freedBuffers] } }
    var released: Bool { lock.withLock { created > 0 && created == finalized && buffers > 0 && buffers == freedBuffers } }
}

private final class FailureReports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports = 0
    func report() { lock.withLock { reports += 1 } }
    var count: Int { lock.withLock { reports } }
}

@Suite(.serialized, .timeLimit(.minutes(5))) struct LinuxClipboardPublisherTests {
    @Test func immutableTargetsAndNoImplicitDisplay() throws {
        let origin = ClipboardOrigin(deviceID: "synthetic-map", keep: false)
        let offer = try LinuxClipboardOffer(.text("synthetic λ"), origin: origin)
        let map = Dictionary(uniqueKeysWithValues: offer.representations.map { ($0.1, $0.0) })
        #expect(map["text/plain;charset=utf-8"] == Data("synthetic λ".utf8))
        #expect(map[ClipboardWriter.secretMarker] == Data("secret".utf8))
        #expect(try JSONDecoder().decode(ClipboardOrigin.self, from: #require(map[ClipboardOrigin.linuxType])).deviceID == origin.deviceID)
        var status: Int32 = 99
        #expect(cf_pub_open(1, "", &status) == nil && status == 0)
        #expect(cf_pub_open(2, "", &status) == nil && status == 0)
    }
    @Test(.enabled(if: FollowNativeSession.runnable, "CI=true: no Xvfb with xclip or nested KWin installed"))
    func nativeTransfersReplacementRetirementAndDisconnect() async throws {
        if ProcessInfo.processInfo.environment["CATFLAP_FOLLOW_NATIVE_CHILD"] == "1" {
            let session = try FollowNativeSession(attached: ProcessInfo.processInfo.environment)
            try #require(String(cString: g_get_home_dir()) == session.root.appendingPathComponent("home").path)
            try #require(String(cString: g_get_user_config_dir()) == session.root.appendingPathComponent("config").path)
            try #require(String(cString: g_get_user_data_dir()) == session.root.appendingPathComponent("share").path)
            do { try await exercise(session) } catch { try await session.closeReaders(); throw error }
            try await session.closeReaders()
            try Data("completed".utf8).write(to: session.root.appendingPathComponent("native-finished"))
        } else {
            let session = try FollowNativeSession()
            do { try await session.start(); try await session.runTestChild(filter: "LinuxClipboardPublisherTests") }
            catch {
                let original = error
                do { try await session.close() } catch { throw FollowNativeSession.Failure.nativeAndCleanup }
                throw original
            }
            try await session.close()
        }
    }
    private func wait(_ condition: @escaping @Sendable () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(30))
        while !(await condition()) {
            guard ContinuousClock.now < until else { throw FollowNativeSession.Failure.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func exercise(_ session: FollowNativeSession) async throws {
        try await session.compilePublisherReader(Self.readerSource)
        let runtime = try AgentRuntime(paths: AgentPaths(directory: session.root.appendingPathComponent("data")))
        let store = await runtime.store
        let transfers = TransferService(store: store, inbox: try TransferInbox(directory: session.root.appendingPathComponent("inbox")))
        let follow = FollowService(store: store, transfers: transfers)
        let loop = try #require(await GtkLoop.start())
        let publisher = try #require(await loop.perform { LinuxClipboardPublisher(loop: loop) })
        let successor = try #require(await loop.perform { LinuxClipboardPublisher(loop: loop) })
        let failures = FailureReports()
        let failed = try #require(await loop.perform { LinuxClipboardPublisher(loop: loop, onFailure: failures.report) })
        let adapter = LinuxFollowAdapter(loop: loop, follow: follow, runtime: runtime, tasks: FollowEffectTasks(), publisher: publisher)
        await follow.setPlatform(adapter)
        var failure: Error?
        do { try await contracts(session, follow, adapter, publisher, successor, failed, failures, loop) }
        catch { failure = error }
        await follow.drain(); await transfers.stop()
        let snapshots = try #require(await loop.perform { () -> [[String: Int]] in
            for owner in [publisher, successor, failed] {
                let descriptor = owner.descriptor
                owner.close()
                #expect(descriptor >= 0 && fcntl(descriptor, F_GETFD) == -1 && errno == EBADF)
            }
            return [publisher.snapshot, successor.snapshot, failed.snapshot]
        })
        for s in snapshots { #expect(s["offers"] == 0 && s["transfers"] == 0 && s["fds"] == 0 && s["timer"] == 0 && s["closed"] == 1) }
        await loop.stop(); await runtime.stop()
        try Data().write(to: session.root.appendingPathComponent("gtk-owner-joined"))
        try JSONEncoder().encode(snapshots).write(to: session.root.appendingPathComponent("publisher-diagnostic.json"))
        if let failure { throw failure }
        try session.stage("drained")
    }
    private func contracts(_ session: FollowNativeSession, _ follow: FollowService, _ adapter: LinuxFollowAdapter,
                           _ publisher: LinuxClipboardPublisher, _ successor: LinuxClipboardPublisher,
                           _ failed: LinuxClipboardPublisher, _ failures: FailureReports, _ loop: GtkLoop) async throws {
        let image = Data([255,216,255,224]) + Data(repeating: 29, count: 20_000_000 - 4)
        let large = try LinuxClipboardOffer(.init(kind: .image, data: image, mime: "image/jpeg"), origin: .init(deviceID: "synthetic-gated", keep: false))
        let small = try LinuxClipboardOffer(.text("synthetic successor λ"), secret: true)
        func publish(_ owner: LinuxClipboardPublisher, _ offer: LinuxClipboardOffer) async throws {
            let lease = follow.admitLocalCopy()
            let result = await loop.perform { Result { try owner.publish(offer, lease: lease) } }
            #expect(try result?.get() == .committed)
        }
        // A controlled native reader holds the first pipe byte / INCR chunk. This
        // witnesses a live transfer, rather than inferring it from elapsed time.
        try await publish(publisher, large)
        let replacing = try await session.startPublisherReader(mode: "replace")
        try await wait { FileManager.default.fileExists(atPath: session.root.appendingPathComponent("replace-ready").path) }
        try await wait { await loop.perform { (publisher.snapshot["transfers"] ?? 0) > 0 } == true }
        try await publish(publisher, small)
        try Data().write(to: session.root.appendingPathComponent("replace-release"))
        try await session.finishPublisherReader(replacing)
        let replacement = try JSONSerialization.jsonObject(with: Data(contentsOf: session.root.appendingPathComponent("replace-result"))) as? [String: Int]
        #expect(replacement?["matches"] == 1 && replacement?["bytes"] == image.count)
        if session.surface == "x11" { #expect(replacement?["incr"] == 1) }
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic successor λ".utf8))
        #expect(try await session.read(ClipboardWriter.secretMarker) == Data("secret".utf8))

        try await publish(publisher, large)
        let early = try await session.startPublisherReader(mode: "early")
        try await wait { FileManager.default.fileExists(atPath: session.root.appendingPathComponent("early-ready").path) }
        try await wait { await loop.perform { (publisher.snapshot["transfers"] ?? 0) > 0 } == true }
        try Data().write(to: session.root.appendingPathComponent("early-release"))
        try await session.finishPublisherReader(early)
        try await wait { await loop.perform { (publisher.snapshot["earlyClosed"] ?? 0) > 0 && publisher.snapshot["transfers"] == 0 } == true }

        try await publish(publisher, large)
        let oldLifetime = follow.admitLocalCopy().lifetimeID
        let retiring = try await session.startPublisherReader(mode: "retire")
        try await wait { FileManager.default.fileExists(atPath: session.root.appendingPathComponent("retire-ready").path) }
        try await wait { await loop.perform { (publisher.snapshot["transfers"] ?? 0) > 0 } == true }
        await follow.setPlatform(nil)
        #expect(await loop.perform { publisher.snapshot["transfers"] == 0 && (publisher.snapshot["cancelled"] ?? 0) > 0 } == true)
        await follow.setPlatform(adapter)
        #expect(follow.admitLocalCopy().lifetimeID != oldLifetime)
        try await publish(publisher, small)
        await loop.perform { publisher.retire(oldLifetime) }
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic successor λ".utf8))
        try Data().write(to: session.root.appendingPathComponent("retire-release"))
        try await session.finishPublisherReader(retiring)

        let stale = follow.admitLocalCopy()
        try await publish(successor, small)
        let result = await loop.perform { Result { try publisher.publish(large, lease: stale) } }
        #expect(try result?.get() == .rejected)
        await loop.perform { publisher.retire(stale.lifetimeID) }
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic successor λ".utf8))
        // Idle publishers wait on their descriptor alone: no timer polls them.
        let idle: @Sendable (LinuxClipboardPublisher) -> Bool = { owner in
            let snapshot = owner.snapshot
            return snapshot["watch"] == 1 && snapshot["timer"] == 0 && owner.status == "active"
        }
        try await wait { await loop.perform { () -> Bool in idle(publisher) && idle(successor) && idle(failed) } == true }
        #expect(await loop.perform { shutdown(failed.descriptor, Int32(SHUT_RDWR)) } == 0)
        try await wait { await loop.perform { failed.snapshot["failed"] == 1 && failed.snapshot["disconnected"] == 1 } == true }
        // The loss is reported once, and the dead descriptor is no longer watched or polled.
        try await wait { failures.count == 1 }
        let stopped = await loop.perform { () -> Bool in
            let snapshot = failed.snapshot
            return snapshot["watch"] == 0 && snapshot["timer"] == 0 && failed.status == "failed"
        }
        #expect(stopped == true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(failures.count == 1)
        let refusedLease = follow.admitLocalCopy()
        let refusal = await loop.perform { () -> Bool in
            do { _ = try failed.publish(large, lease: refusedLease); return false } catch { return true }
        }
        #expect(refusal == true)
        #expect(refusedLease.commit {} == .committed)
        #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic successor λ".utf8))
        if session.surface == "kwin" {
            for scenario in ["no-seat", "no-manager"] {
                _ = try await session.startPublisherReader(mode: scenario)
                try await wait { FileManager.default.fileExists(atPath: session.root.appendingPathComponent(scenario + "-ready").path) }
                #expect(await loop.perform {
                    var status: Int32 = 99
                    let p = cf_pub_open(1, "publisher-" + scenario, &status)
                    if let p { cf_pub_close(p) }
                    return p == nil && status == 0
                } == true)
            }
            let lifetime = GDKFinalizationWitness()
            let fallback = try #require(await loop.perform {
                LinuxClipboardPublisher(loop: loop, waylandDisplayName: "publisher-no-manager", observeGDKProvider: lifetime.observe, makeGDKBytes: lifetime.makeBytes)
            })
            let window = try #require(await loop.perform { PublisherFallbackWindow(loop: loop) })
            do {
                try session.stage("fallback-window")
                try await wait { await loop.perform { window.active } == true }
                // Focus alone does not provide GTK's implicit-grab serial. The input
                // helper is confined to this newly owned compositor and this only window.
                let input = try await session.startPublisherReader(mode: "input")
                try await session.finishPublisherReader(input)
                try await wait { await loop.perform { window.keyObserved } == true }
                try session.stage("fallback-ordinary")
                #expect(fallback.backend == "gdk-unprotected-only" && fallback.openStatus == 0)
                let ordinary = try LinuxClipboardOffer(.text("synthetic fallback ordinary"), origin: .init(deviceID: "synthetic-fallback", keep: true))
                try await publish(fallback, ordinary)
                #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic fallback ordinary".utf8))
                let origin = try JSONDecoder().decode(ClipboardOrigin.self, from: try await session.read(ClipboardOrigin.linuxType))
                #expect(origin.deviceID == "synthetic-fallback" && origin.keep)
                try session.stage("fallback-protected-refusal")
                let protectedLease = follow.admitLocalCopy()
                #expect(await loop.perform {
                    do { _ = try fallback.publish(small, lease: protectedLease); return false } catch { return true }
                } == true)
                #expect(protectedLease.commit {} == .committed)
                #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic fallback ordinary".utf8))
                try session.stage("fallback-stale-and-successor")
                let staleFallback = follow.admitLocalCopy()
                try await publish(fallback, ordinary)
                let rejected = await loop.perform { Result { try fallback.publish(ordinary, lease: staleFallback) } }
                #expect(try rejected?.get() == .rejected)
                let barrier = try await session.startPublisherReader(mode: "successor-barrier")
                let successorLease = follow.admitLocalCopy()
                let pendingEventProof = try #require(await loop.perform { () -> Result<Bool, Error> in Result {
                    let clipboard = gdk_display_get_clipboard(gdk_display_get_default())!
                    let before = gdk_clipboard_get_content(clipboard)
                    guard before != nil else { throw FollowNativeSession.Failure.startup }
                    #expect(try successor.publish(small, lease: successorLease) == .committed)
                    try Data().write(to: session.root.appendingPathComponent("successor-barrier-release"))
                    let until = Date().addingTimeInterval(10)
                    while !FileManager.default.fileExists(atPath: session.root.appendingPathComponent("successor-barrier-ready").path) {
                        guard Date() < until else { throw FollowNativeSession.Failure.timeout }
                        usleep(1000)
                    }
                    // The independent observer acknowledged the server's successor. This
                    // same GTK callback has not dispatched its ownership/cancel event.
                    let stillCached = gdk_clipboard_get_content(clipboard) == before
                    fallback.retire(staleFallback.lifetimeID); fallback.close()
                    return stillCached
                } })
                #expect(try pendingEventProof.get())
                try await session.finishPublisherReader(barrier)
                #expect(try await session.read("text/plain;charset=utf-8") == Data("synthetic successor λ".utf8))
                #expect(try await session.read(ClipboardWriter.secretMarker) == Data("secret".utf8))
                #expect(await loop.perform { fallback.snapshot["fallbackOffers"] == 0 && fallback.snapshot["closed"] == 1 && fallback.descriptor == -1 } == true)
                try await wait { lifetime.released }
                #expect(lifetime.counts["created"] == 3 * (ordinary.representations.count + 1))
                try JSONEncoder().encode(["retireThenClose": lifetime.counts]).write(to: session.root.appendingPathComponent("gdk-finalization.json"))

                // Independent CLOSE-ONLY: a fresh owner has not been retired. A new
                // reader acknowledges the successor while this GTK callback is blocked.
                let closeLifetime = GDKFinalizationWitness()
                let closeOnly = try #require(await loop.perform {
                    LinuxClipboardPublisher(loop: loop, waylandDisplayName: "publisher-no-manager", observeGDKProvider: closeLifetime.observe, makeGDKBytes: closeLifetime.makeBytes)
                })
                do {
                    defer { try? JSONEncoder().encode(["retireThenClose": lifetime.counts, "closeOnly": closeLifetime.counts]).write(to: session.root.appendingPathComponent("gdk-finalization.json")) }
                    try session.stage("fallback-close-only-prepare")
                    // A new Copy after a foreign selection needs a new input serial.
                    // Reset on the owner thread; wait for the new confined key event.
                    await loop.perform { window.keyObserved = false }
                    let closeInput = try await session.startPublisherReader(mode: "input")
                    try await session.finishPublisherReader(closeInput)
                    try await wait { await loop.perform { window.keyObserved } == true }
                    try session.recordLifecycle(.initialPublish, .entered)
                    do { try await publish(closeOnly, ordinary); try session.recordLifecycle(.initialPublish, .returned) }
                    catch { try session.recordLifecycle(.initialPublish, .threw); throw error }
                    #expect(try await session.read("text/plain;charset=utf-8", lifecycle: .initialRead, expected: Data("synthetic fallback ordinary".utf8)) == Data("synthetic fallback ordinary".utf8))
                    try session.stage("fallback-close-only-pending")
                    let closeBarrier = try await session.startPublisherReader(mode: "close-barrier")
                    let closeSuccessorLease = follow.admitLocalCopy()
                    let closeProof = try #require(await loop.perform { () -> Result<Bool, Error> in Result {
                        let clipboard = gdk_display_get_clipboard(gdk_display_get_default())!
                        let before = gdk_clipboard_get_content(clipboard)
                        guard before != nil else { throw FollowNativeSession.Failure.startup }
                        #expect(try successor.publish(small, lease: closeSuccessorLease) == .committed)
                        try Data().write(to: session.root.appendingPathComponent("close-barrier-release"))
                        let until = Date().addingTimeInterval(10)
                        try session.recordLifecycle(.barrierAcknowledged, .entered)
                        while !FileManager.default.fileExists(atPath: session.root.appendingPathComponent("close-barrier-ready").path) {
                            guard Date() < until else { try session.recordLifecycle(.barrierAcknowledged, .timeout); throw FollowNativeSession.Failure.timeout }
                            usleep(1000)
                        }
                        try session.recordLifecycle(.barrierAcknowledged, .acknowledged)
                        let stillCached = gdk_clipboard_get_content(clipboard) == before
                        try session.recordLifecycle(.cachedBeforeClose, stillCached ? .exactMatch : .mismatch)
                        try session.recordLifecycle(.closeInvocation, .entered)
                        closeOnly.close()
                        try session.recordLifecycle(.closeInvocation, .returned)
                        return stillCached
                    } })
                    #expect(try closeProof.get())
                    try await session.finishPublisherReader(closeBarrier)
                    #expect(try await session.read("text/plain;charset=utf-8", lifecycle: .successorBody, expected: Data("synthetic successor λ".utf8)) == Data("synthetic successor λ".utf8))
                    #expect(try await session.read(ClipboardWriter.secretMarker, lifecycle: .successorMarker, expected: Data("secret".utf8)) == Data("secret".utf8))
                    try session.stage("fallback-close-only-preserved")
                    try session.recordLifecycle(.finalization, .entered)
                    do { try await wait { closeLifetime.released }; try session.recordLifecycle(.finalization, .completed) }
                    catch FollowNativeSession.Failure.timeout { try session.recordLifecycle(.finalization, .timeout); throw FollowNativeSession.Failure.timeout }
                    catch { try session.recordLifecycle(.finalization, .threw); throw error }
                    try session.stage("fallback-close-only-released")
                    #expect(closeLifetime.counts["created"] == ordinary.representations.count + 1)
                    #expect(await loop.perform { closeOnly.descriptor == -1 && closeOnly.snapshot["timer"] == 0 && closeOnly.snapshot["closed"] == 1 } == true)
                    try JSONEncoder().encode(["retireThenClose": lifetime.counts, "closeOnly": closeLifetime.counts]).write(to: session.root.appendingPathComponent("gdk-finalization.json"))
                } catch { await loop.perform { closeOnly.close() }; throw error }
            } catch { await loop.perform { fallback.close(); window.close() }; throw error }
            await loop.perform { window.close() }
        }
    }

    static let readerSource = #"""
#define _GNU_SOURCE
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <wayland-client.h>
#include <wayland-server.h>
#include "ext-data-control-v1-client-protocol.h"
#include "wlr-data-control-unstable-v1-client-protocol.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <poll.h>
#include <time.h>
static char ready[1024],release[1024],result[1024];
static const char *mode;
static size_t bytes;
static int matches=1,incremental;
static void touch(const char *p){FILE *f=fopen(p,"w");if(!f)exit(20);fclose(f);}
static int gate(void){touch(ready);for(int i=0;i<30000 && access(release,F_OK);i++)usleep(1000);if(access(release,F_OK))exit(21);return strcmp(mode,"replace")!=0;}
static void consume(const unsigned char *p,size_t n){for(size_t i=0;i<n;i++,bytes++){unsigned char expected=bytes==0?255:bytes==1?216:bytes==2?255:bytes==3?224:29;if(p[i]!=expected)matches=0;}}
static void finish(void){FILE *f=fopen(result,"w");if(!f)exit(22);fprintf(f,"{\"bytes\":%zu,\"matches\":%d,\"incr\":%d}",bytes,matches,incremental);fclose(f);}
static void x11(void){
 Display *d=XOpenDisplay(NULL);if(!d)exit(2);Window w=XCreateSimpleWindow(d,DefaultRootWindow(d),0,0,1,1,0,0,0);XSelectInput(d,w,PropertyChangeMask);
 Atom clipboard=XInternAtom(d,"CLIPBOARD",False),target=XInternAtom(d,"image/jpeg",False),property=XInternAtom(d,"PUBLISHER_PROBE",False),incr=XInternAtom(d,"INCR",False);
 XConvertSelection(d,clipboard,target,property,w,CurrentTime);XFlush(d);int notified=0,gated=0;
 for(;;){
  struct pollfd fd={ConnectionNumber(d),POLLIN,0};if(!XPending(d) && poll(&fd,1,30000)<=0)exit(3);XEvent e;XNextEvent(d,&e);
  if(e.type==SelectionNotify){if(e.xselection.property==None)exit(4);notified=1;}
  else if(e.type!=PropertyNotify || e.xproperty.state!=PropertyNewValue || !notified)continue;
  Atom actual;int format;unsigned long count,after;unsigned char *data=NULL;
  if(XGetWindowProperty(d,w,property,0,20000000,False,AnyPropertyType,&actual,&format,&count,&after,&data)!=Success)exit(5);
  if(actual==incr){incremental=1;XFree(data);XDeleteProperty(d,w,property);XFlush(d);continue;}
  if(format!=8 || after)exit(6);consume(data,count);XFree(data);
  if(!gated && count){gated=1;if(gate()){XCloseDisplay(d);finish();return;}}
  XDeleteProperty(d,w,property);XFlush(d);if(!incremental || !count)break;
 }
 XCloseDisplay(d);finish();
}
static const struct wl_message fake_requests[]={{"authenticate","ss",NULL},{"pointer_motion","ff",NULL},{"button","uu",NULL},{"axis","uf",NULL},{"touch_down","2uff",NULL},{"touch_motion","2uff",NULL},{"touch_up","2u",NULL},{"touch_cancel","2",NULL},{"touch_frame","2",NULL},{"pointer_motion_absolute","3ff",NULL},{"keyboard_key","4uu",NULL}};
static const struct wl_interface fake_interface={"org_kde_kwin_fake_input",4,11,fake_requests,0,NULL};
static struct wl_proxy *fake;
static struct wl_seat *seat;
static struct ext_data_control_manager_v1 *ext;
static struct zwlr_data_control_manager_v1 *wlr;
static struct ext_data_control_offer_v1 *eo;
static struct zwlr_data_control_offer_v1 *wo;
static int chosen,secret_seen;
static void type_e(void *a,struct ext_data_control_offer_v1 *o,const char *t){(void)a;(void)o;if(!strcmp(t,"x-kde-passwordManagerHint"))secret_seen=1;}
static void type_w(void *a,struct zwlr_data_control_offer_v1 *o,const char *t){(void)a;(void)o;if(!strcmp(t,"x-kde-passwordManagerHint"))secret_seen=1;}
static const struct ext_data_control_offer_v1_listener el={.offer=type_e};
static const struct zwlr_data_control_offer_v1_listener wl={.offer=type_w};
static void offer_e(void *a,struct ext_data_control_device_v1 *d,struct ext_data_control_offer_v1 *o){(void)a;(void)d;ext_data_control_offer_v1_add_listener(o,&el,NULL);}
static void offer_w(void *a,struct zwlr_data_control_device_v1 *d,struct zwlr_data_control_offer_v1 *o){(void)a;(void)d;zwlr_data_control_offer_v1_add_listener(o,&wl,NULL);}
static void select_e(void *a,struct ext_data_control_device_v1 *d,struct ext_data_control_offer_v1 *o){(void)a;(void)d;eo=o;chosen=1;}
static void select_w(void *a,struct zwlr_data_control_device_v1 *d,struct zwlr_data_control_offer_v1 *o){(void)a;(void)d;wo=o;chosen=1;}
static void done_e(void *a,struct ext_data_control_device_v1 *d){(void)a;(void)d;exit(7);}
static void done_w(void *a,struct zwlr_data_control_device_v1 *d){(void)a;(void)d;exit(7);}
static void primary_e(void *a,struct ext_data_control_device_v1 *d,struct ext_data_control_offer_v1 *o){(void)a;(void)d;if(o)ext_data_control_offer_v1_destroy(o);}
static void primary_w(void *a,struct zwlr_data_control_device_v1 *d,struct zwlr_data_control_offer_v1 *o){(void)a;(void)d;if(o)zwlr_data_control_offer_v1_destroy(o);}
static const struct ext_data_control_device_v1_listener ed={.data_offer=offer_e,.selection=select_e,.finished=done_e,.primary_selection=primary_e};
static const struct zwlr_data_control_device_v1_listener wd={.data_offer=offer_w,.selection=select_w,.finished=done_w,.primary_selection=primary_w};
static void global(void *a,struct wl_registry *r,uint32_t n,const char *name,uint32_t v){(void)a;
 if(!strcmp(mode,"input") && !strcmp(name,"org_kde_kwin_fake_input") && v>=4)fake=wl_registry_bind(r,n,&fake_interface,4);
 if(!strcmp(name,"wl_seat"))seat=wl_registry_bind(r,n,&wl_seat_interface,1);
 if(!strcmp(name,"ext_data_control_manager_v1"))ext=wl_registry_bind(r,n,&ext_data_control_manager_v1_interface,1);
 if(!strcmp(name,"zwlr_data_control_manager_v1"))wlr=wl_registry_bind(r,n,&zwlr_data_control_manager_v1_interface,v<2?v:2);
}
static void remove_global(void *a,struct wl_registry *r,uint32_t n){(void)a;(void)r;(void)n;}
static const struct wl_registry_listener registry={global,remove_global};
static void input(void){
 struct wl_display *d=wl_display_connect("follow-native");if(!d)exit(30);struct wl_registry *r=wl_display_get_registry(d);wl_registry_add_listener(r,&registry,NULL);if(wl_display_roundtrip(d)<0 || !fake)exit(31);
 wl_proxy_marshal(fake,0,"Catflap isolated test","Synthetic key in newly owned private compositor only");
 wl_proxy_marshal(fake,10,194u,1u);wl_proxy_marshal(fake,10,194u,0u);
 if(wl_display_roundtrip(d)<0)exit(32);wl_proxy_destroy(fake);wl_registry_destroy(r);wl_display_disconnect(d);
}
static void wayland(void){
 if(strstr(mode,"-barrier")){for(int i=0;i<10000 && access(release,F_OK);i++)usleep(1000);if(access(release,F_OK))exit(33);}
 struct wl_display *d=wl_display_connect(NULL);if(!d)exit(8);struct wl_registry *r=wl_display_get_registry(d);wl_registry_add_listener(r,&registry,NULL);if(wl_display_roundtrip(d)<0 || !seat || (!ext&&!wlr))exit(9);
 if(ext){struct ext_data_control_device_v1 *v=ext_data_control_manager_v1_get_data_device(ext,seat);ext_data_control_device_v1_add_listener(v,&ed,NULL);}else{struct zwlr_data_control_device_v1 *v=zwlr_data_control_manager_v1_get_data_device(wlr,seat);zwlr_data_control_device_v1_add_listener(v,&wd,NULL);}
 if(strstr(mode,"-barrier")){while(!chosen || !secret_seen)if(wl_display_dispatch(d)<0)exit(34);touch(ready);wl_display_disconnect(d);return;}
 while(!chosen)if(wl_display_dispatch(d)<0)exit(10);int pipefd[2];if(pipe(pipefd))exit(11);
 if(ext&&eo)ext_data_control_offer_v1_receive(eo,"image/jpeg",pipefd[1]);else if(wo)zwlr_data_control_offer_v1_receive(wo,"image/jpeg",pipefd[1]);else exit(12);
 close(pipefd[1]);wl_display_flush(d);unsigned char buffer[65536];int gated=0;
 for(;;){struct pollfd p={pipefd[0],POLLIN,0};if(poll(&p,1,30000)<=0)exit(13);ssize_t n=read(pipefd[0],buffer,gated?sizeof(buffer):1);if(n<0)exit(14);if(!n)break;consume(buffer,(size_t)n);if(!gated){gated=1;if(gate())break;}}
 close(pipefd[0]);wl_display_disconnect(d);finish();
}
static void bind_server(struct wl_client *c,void *data,uint32_t v,uint32_t id){wl_resource_create(c,data,(int)v,id);}
static void server(void){
 struct wl_display *d=wl_display_create();if(!d)exit(15);
 const struct wl_interface *i=!strcmp(mode,"no-seat")?&ext_data_control_manager_v1_interface:&wl_seat_interface;
 wl_global_create(d,i,1,(void*)i,bind_server);char socket[128];snprintf(socket,sizeof(socket),"publisher-%s",mode);if(wl_display_add_socket(d,socket))exit(16);touch(ready);wl_display_run(d);wl_display_destroy(d);
}
int main(int argc,char **argv){if(argc!=4)return 1;mode=argv[2];snprintf(ready,sizeof(ready),"%s/%s-ready",argv[3],mode);snprintf(release,sizeof(release),"%s/%s-release",argv[3],mode);snprintf(result,sizeof(result),"%s/%s-result",argv[3],mode);
 if(!strcmp(mode,"input")){input();return 0;}
 if(!strcmp(mode,"no-seat")||!strcmp(mode,"no-manager")){server();return 0;}
 if(!strcmp(argv[1],"x11"))x11();else wayland();return 0;}
"""#
}
