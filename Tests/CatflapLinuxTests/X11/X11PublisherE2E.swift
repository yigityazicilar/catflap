import CDataControl
import Foundation
import Glibc
import XCTest

/// The X11 selection owner behind Follow and Copy (CDataControl's publisher), driven on a
/// private Xvfb. The test thread owns the publisher and answers requests between polls.
final class X11PublisherE2E: XCTestCase {
    private func open(_ session: X11Session) throws -> OpaquePointer {
        try session.startDesktop(windowManager: false)
        let display = try XCTUnwrap(session.environment["DISPLAY"])
        // XCB reads the cookie file while it connects, and only then.
        let saved = getenv("XAUTHORITY").map { String(cString: $0) }
        setenv("XAUTHORITY", try XCTUnwrap(session.environment["XAUTHORITY"]), 1)
        defer { if let saved { setenv("XAUTHORITY", saved, 1) } else { unsetenv("XAUTHORITY") } }
        var status: Int32 = 0
        let publisher = cf_pub_open(2, display, &status)
        XCTAssertEqual(status, 1)
        return try XCTUnwrap(publisher)
    }

    private func prepared(_ publisher: OpaquePointer, _ text: String) throws -> OpaquePointer {
        let offer = try XCTUnwrap(cf_pub_offer_create(publisher, UUID().uuidString))
        let bytes = Array(text.utf8)
        XCTAssertEqual(cf_pub_offer_add(offer, "UTF8_STRING", bytes, bytes.count), 1)
        XCTAssertEqual(cf_pub_offer_prepare(offer), 1)
        return offer
    }

    /// What another client receives for `target` asked at `time` (0: CurrentTime).
    private func convert(_ session: X11Session, _ publisher: OpaquePointer, _ target: String, time: UInt32 = 0) throws -> String {
        let output = session.root.appendingPathComponent("convert-" + UUID().uuidString)
        let child = try session.launch(try session.helperPath(), ["convert", target, String(time)], output: output, log: "convert")
        let end = Date().addingTimeInterval(20)
        while child.isRunning && Date() < end { cf_pub_poll(publisher); usleep(2000) }
        guard session.wait(child, seconds: 0) else {
            kill(child.processIdentifier, SIGKILL); _ = session.wait(child, seconds: 5)
            throw X11TestError.timedOut("convert " + target)
        }
        XCTAssertEqual(child.terminationStatus, 0, session.log("convert"))
        return String(decoding: try Data(contentsOf: output), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Ownership is taken at a real server time, which TIMESTAMP reports, and a request
    /// timed before it is refused (ICCCM 2.1, 2.2, 2.6.2).
    func testOwnerUsesServerTimeAnswersTimestampAndRefusesOlderRequests() throws {
        let session = try X11Session()
        let publisher = try open(session)
        defer { cf_pub_close(publisher) }
        let offer = try prepared(publisher, "synthetic stamped owner")
        XCTAssertEqual(cf_pub_offer_commit(offer), 1)
        cf_pub_offer_discard(offer)

        let targets = try convert(session, publisher, "TARGETS").split(separator: " ").map(String.init)
        XCTAssertEqual(Array(targets.prefix(2)), ["ATOM", "32"])
        XCTAssertTrue(targets.contains("TIMESTAMP") && targets.contains("UTF8_STRING"), "\(targets)")
        let stamp = try convert(session, publisher, "TIMESTAMP").split(separator: " ").map(String.init)
        XCTAssertEqual(Array(stamp.prefix(2)), ["INTEGER", "32"])
        let acquired = try XCTUnwrap(stamp.count == 3 ? UInt32(stamp[2]) : nil, "\(stamp)")
        XCTAssertNotEqual(acquired, 0, "ownership was taken at CurrentTime")

        let body = "UTF8_STRING 8 synthetic stamped owner"
        XCTAssertEqual(try convert(session, publisher, "UTF8_STRING"), body)
        XCTAssertEqual(try convert(session, publisher, "UTF8_STRING", time: acquired), body)
        XCTAssertEqual(try convert(session, publisher, "UTF8_STRING", time: acquired &+ 1000), body)
        XCTAssertEqual(try convert(session, publisher, "UTF8_STRING", time: acquired &- 1), "none")
        XCTAssertEqual(try convert(session, publisher, "TARGETS", time: acquired &- 1), "none")
    }

    /// A client that took CLIPBOARD after this offer's time keeps it: the server ignores the
    /// older SetSelectionOwner, and commit says so instead of reporting a takeover.
    func testANewerOwnerIsNeitherReplacedNorReportedAsReplaced() throws {
        let session = try X11Session()
        let publisher = try open(session)
        defer { cf_pub_close(publisher) }
        let offer = try prepared(publisher, "synthetic late owner")
        Thread.sleep(forTimeInterval: 0.05)
        let log = session.root.appendingPathComponent("owner-log")
        try session.launch(try session.helperPath(), ["owner", log.path, "synthetic newer owner", "UTF8_STRING"], log: "owner")
        XCTAssertTrue(session.eventually { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("owner") }, session.log("owner"))

        XCTAssertEqual(cf_pub_offer_commit(offer), -1)
        cf_pub_offer_discard(offer)
        XCTAssertEqual(cf_pub_snapshot(publisher).submitted, 0)
        XCTAssertEqual(try convert(session, publisher, "UTF8_STRING"), "UTF8_STRING 8 synthetic newer owner")
        XCTAssertFalse(((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains("cleared"), "the newer owner lost CLIPBOARD")
    }

    /// Closing with an offer handle still held detaches the handle: it is refused afterwards
    /// and discarding it touches nothing of the closed publisher.
    func testCloseWithAHeldOfferDetachesIt() throws {
        let session = try X11Session()
        let publisher = try open(session)
        let held = try prepared(publisher, "synthetic held offer")
        let committed = try prepared(publisher, "synthetic committed held offer")
        XCTAssertEqual(cf_pub_offer_commit(committed), 1)
        XCTAssertEqual(cf_pub_snapshot(publisher).offers, 2)
        cf_pub_close(publisher)
        let bytes = Array("synthetic late part".utf8)
        for offer in [held, committed] {
            XCTAssertEqual(cf_pub_offer_add(offer, "text/plain", bytes, bytes.count), 0)
            XCTAssertEqual(cf_pub_offer_prepare(offer), 0)
            XCTAssertEqual(cf_pub_offer_commit(offer), 0)
            cf_pub_offer_discard(offer)
        }
    }
}
