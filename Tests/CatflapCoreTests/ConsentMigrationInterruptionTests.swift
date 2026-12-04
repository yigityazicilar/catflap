import CSQLite
import Foundation
import Testing
@testable import CatflapCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

private func migrationScalar(_ db: OpaquePointer, _ sql: String) -> String? {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(statement) }
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
    return String(cString: text)
}
private func migrationRaw(_ paths: AgentPaths, _ sql: String) throws -> String {
    var db: OpaquePointer?
    guard sqlite3_open_v2(paths.database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else { throw AgentError.storage }
    defer { sqlite3_close(db) }
    guard let value = migrationScalar(db, sql) else { throw AgentError.storage }
    return value
}
// Runs only in the explicitly spawned fixture. The trace observes the actual Store.init
// SQL, without rewriting it or supplying a parallel implementation of the migration.
private let migrationTrace: @convention(c) (UInt32, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int32 = { event, _, statement, _ in
    guard event == UInt32(SQLITE_TRACE_STMT), let statement else { return 0 }
    let stmt = OpaquePointer(statement)
    guard let sql = sqlite3_sql(stmt), String(cString: sql).hasPrefix("UPDATE settings SET value='ask'"),
          let db = sqlite3_db_handle(stmt),
          let marker = ProcessInfo.processInfo.environment["CATFLAP_CONSENT_MIGRATION_MARKER"] else { return 0 }
    let insideTransaction = sqlite3_get_autocommit(db) == 0
    let firstReset = migrationScalar(db, "SELECT CAST(value AS TEXT) FROM settings WHERE key='clipboard.follow_permission.peer'") == "unset"
    let secondNotReset = migrationScalar(db, "SELECT CAST(value AS TEXT) FROM settings WHERE key='links.open_policy.peer'") == "always"
    let versionNotAccepted = migrationScalar(db, "PRAGMA user_version") == "3"
    guard insideTransaction && firstReset && secondNotReset && versionNotAccepted else { return 0 }
    // The marker is metadata only and is published only at the controlled partial-write point.
    let receipt: [String: Any] = ["pid": getpid(), "in_transaction": true, "first_reset": true, "second_not_reset": true, "version_not_accepted": true]
    do { try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: URL(fileURLWithPath: marker), options: .atomic) }
    catch { return 0 }
    while true { _ = pause() }
}
private let migrationExtension: @convention(c) (OpaquePointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeRawPointer?) -> Int32 = { db, _, _ in
    guard let db else { return SQLITE_ERROR }
    return sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_STMT), migrationTrace, nil)
}

@Suite(.timeLimit(.minutes(1))) struct ConsentMigrationInterruptionTests {
    // Child entry point is a no-op in the ordinary suite. It never uses a live/user path.
    @Test func disposableMigrationProcess() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["CATFLAP_CONSENT_MIGRATION_CHILD"], env["CATFLAP_CONSENT_MIGRATION_MARKER"] != nil else { return }
        let function = unsafeBitCast(migrationExtension, to: (@convention(c) () -> Void).self)
        guard sqlite3_auto_extension(function) == SQLITE_OK else { throw AgentError.storage }
        defer { sqlite3_reset_auto_extension() }
        _ = try Store(paths: AgentPaths(directory: URL(fileURLWithPath: directory)))
        Issue.record("Disposable migration did not stop at the in-transaction checkpoint")
    }
    /// This test binary again, running only `filter`. On Linux the binary is the test runner
    /// itself; on macOS `swift test` runs Swift Testing through swiftpm-testing-helper, which
    /// needs the bundle it was given.
    static func childArguments(filter: String) throws -> [String] {
        #if os(macOS)
        let parent = CommandLine.arguments
        guard let index = parent.firstIndex(of: "--test-bundle-path"), index + 1 < parent.count else {
            Issue.record("No --test-bundle-path among the runner's arguments: \(parent.dropFirst())")
            throw AgentError.storage
        }
        return ["--test-bundle-path", parent[index + 1], "--testing-library", "swift-testing", "--filter", filter]
        #else
        return ["--testing-library", "swift-testing", "--filter", filter]
        #endif
    }
    @Test func actualProductMigrationProcessDeathRollsBackBeforeRecovery() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        try legacyConsentStore(paths, version: 3)
        let marker = paths.directory.appendingPathComponent("checkpoint.json")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = try Self.childArguments(filter: "ConsentMigrationInterruptionTests/disposableMigrationProcess")
        var environment = ProcessInfo.processInfo.environment
        environment["CATFLAP_CONSENT_MIGRATION_CHILD"] = paths.directory.path
        environment["CATFLAP_CONSENT_MIGRATION_MARKER"] = marker.path
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        var reaped = false
        defer {
            if !reaped {
                // This is the disposable interruption fixture only, never ordinary teardown.
                if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: marker.path) && child.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let checkpoint = FileManager.default.fileExists(atPath: marker.path)
        #expect(checkpoint)
        guard checkpoint else { throw AgentError.storage }
        let observed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any])
        #expect(observed["pid"] as? Int32 == child.processIdentifier)
        #expect(observed["in_transaction"] as? Bool == true)
        #expect(observed["first_reset"] as? Bool == true)
        #expect(observed["second_not_reset"] as? Bool == true)
        #expect(observed["version_not_accepted"] as? Bool == true)
        #expect(kill(child.processIdentifier, SIGKILL) == 0)
        child.waitUntilExit(); reaped = true
        #expect(child.terminationReason == .uncaughtSignal)
        #expect(child.terminationStatus == SIGKILL)
        #expect(!child.isRunning)
        // No product Store/AgentRuntime construction has happened in this parent yet.
        #expect(try migrationRaw(paths, "PRAGMA user_version") == "3")
        #expect(try migrationRaw(paths, "SELECT CAST(value AS TEXT) FROM settings WHERE key='clipboard.follow_permission.peer'") == "allowed")
        #expect(try migrationRaw(paths, "SELECT CAST(value AS TEXT) FROM settings WHERE key='links.open_policy.peer'") == "always")
        let clipboardIntact = try migrationRaw(paths, "SELECT hex(content) FROM clipboard WHERE id='clip'") == "6B657074"
        let textIntact = try migrationRaw(paths, "SELECT text FROM history WHERE id='history'") == "kept"
        #expect(clipboardIntact && textIntact)
        let recovered = try Store(paths: paths)
        #expect(try await recovered.schemaVersion() == 4)
        #expect(try await recovered.setting("clipboard.follow_permission.peer") == "unset")
        #expect(try await recovered.setting("links.open_policy.peer") == "ask")
        #expect(try await recovered.setting("clipboard.follow_permission.other") == "refused")
        #expect(try await recovered.setting("links.open_policy.other") == "ask")
        #expect(try await recovered.setting("unrelated") == "allowed")
        let preservedClipboard = try await recovered.query("SELECT content FROM clipboard WHERE id='clip'").first?["content"] == .blob(Data("kept".utf8))
        let preservedHistory = try await recovered.history().first?.text == "kept"
        let preservedIdentity = try await recovered.devices().first?.pairSecret == Data([1])
        #expect(preservedClipboard && preservedHistory && preservedIdentity)
        try await recovered.setSetting("clipboard.follow_permission.peer", value: "allowed")
        try await recovered.setSetting("links.open_policy.peer", value: "always")
        let reopened = try Store(paths: paths)
        #expect(try await reopened.schemaVersion() == 4)
        #expect(try await reopened.setting("clipboard.follow_permission.peer") == "allowed")
        #expect(try await reopened.setting("links.open_policy.peer") == "always")
        if let directory = ProcessInfo.processInfo.environment["CATFLAP_CONSENT_DEATH_RECEIPTS"] {
            let receipt: [String: Any] = [
                "classification": "intentional_owned_migration_process_death",
                "pid": child.processIdentifier, "executable": child.executableURL!.path,
                "checkpoint": observed, "expected_signal": SIGKILL,
                "termination_signal": child.terminationStatus, "reaped": reaped,
                "raw_observer_before_recovery": true, "outer_test_completed": true
            ]
            let output = URL(fileURLWithPath: directory).appendingPathComponent(UUID().uuidString + ".json")
            try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: output)
        }
    }
}
