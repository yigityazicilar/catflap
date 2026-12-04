import CSQLite
import Foundation
import Testing
@testable import CatflapCore

func consentSQL(_ paths: AgentPaths, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(paths.database.path, &db) == SQLITE_OK, let db else { throw AgentError.storage }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AgentError.storage }
}
func legacyConsentStore(_ paths: AgentPaths, version: Int) throws {
    try consentSQL(paths, """
        CREATE TABLE devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, client_public_key TEXT NOT NULL, address TEXT NOT NULL, pair_secret BLOB NOT NULL, build TEXT NOT NULL, paired_at REAL NOT NULL, last_sent_at REAL);
        CREATE TABLE history (id TEXT NOT NULL, device_id TEXT NOT NULL, timestamp REAL NOT NULL, direction TEXT NOT NULL, kind TEXT NOT NULL, size INTEGER NOT NULL, status TEXT NOT NULL, text TEXT, path TEXT, sha256 TEXT, keep INTEGER NOT NULL DEFAULT 1, target_name TEXT, PRIMARY KEY(device_id,id));
        CREATE TABLE clipboard (id TEXT PRIMARY KEY, timestamp REAL NOT NULL, kind TEXT NOT NULL, content BLOB, mime TEXT, kept INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE settings (key TEXT PRIMARY KEY, value BLOB NOT NULL);
        INSERT INTO settings VALUES('clipboard.follow_permission.peer','allowed'),('clipboard.follow_permission.other','refused'),('links.open_policy.peer','always'),('links.open_policy.other','ask'),('unrelated','allowed');
        INSERT INTO history(id,device_id,timestamp,direction,kind,size,status,text) VALUES('history','peer',1,'received','text',4,'ok','kept');
        INSERT INTO clipboard VALUES('clip',1,'text',x'6b657074',NULL,1);
        INSERT INTO devices VALUES('peer','Synthetic','key','address','AQ==','test',1,NULL);
        PRAGMA user_version=1;
        """)
    if version >= 2 { try consentSQL(paths, Store.migrationToV2) }
    if version >= 3 { try consentSQL(paths, Store.migrationToV3) }
}
@Suite struct ConsentMigrationTests {
    @Test(arguments: [1, 2, 3]) func legacyPositiveConsentRequiresReconfirmationExactlyOnce(version: Int) async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        try legacyConsentStore(paths, version: version)
        let store = try Store(paths: paths)
        #expect(try await store.schemaVersion() == 4)
        #expect(try await store.setting("clipboard.follow_permission.peer") == "unset")
        #expect(try await store.setting("links.open_policy.peer") == "ask")
        #expect(try await store.setting("clipboard.follow_permission.other") == "refused")
        #expect(try await store.setting("links.open_policy.other") == "ask")
        #expect(try await store.setting("unrelated") == "allowed")
        #expect(try await store.history().count == 1)
        #expect(try await store.devices().count == 1)
        #expect(try await store.query("SELECT content FROM clipboard").count == 1)
        let clipboardBytesPreserved = try await store.query("SELECT content FROM clipboard WHERE id='clip'").first?["content"] == .blob(Data("kept".utf8))
        let historyBytesPreserved = try await store.history().first?.text.map { Data($0.utf8) } == Data("kept".utf8)
        let identityPreserved = try await store.devices().first?.pairSecret == Data([1])
        #expect(clipboardBytesPreserved && historyBytesPreserved && identityPreserved)
        try await store.setSetting("clipboard.follow_permission.peer", value: "allowed")
        try await store.setSetting("links.open_policy.peer", value: "always")
        let reopened = try Store(paths: paths)
        #expect(try await reopened.setting("clipboard.follow_permission.peer") == "allowed")
        #expect(try await reopened.setting("links.open_policy.peer") == "always")
    }
    @Test func migrationTriggerFailureRollsBackBothConsentAndVersionThenRetries() async throws {
        let paths = try storeTestPaths(); defer { removeStoreTestPaths(paths) }
        try legacyConsentStore(paths, version: 3)
        try consentSQL(paths, "CREATE TRIGGER fail_consent BEFORE UPDATE ON settings WHEN NEW.key='links.open_policy.peer' BEGIN SELECT RAISE(ABORT,'synthetic'); END;")
        #expect(throws: AgentError.storage) { _ = try Store(paths: paths) }
        // A raw SQLite observer does not run the product migration before inspecting rollback.
        var db: OpaquePointer?; #expect(sqlite3_open(paths.database.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "SELECT value FROM settings WHERE key='clipboard.follow_permission.peer'", -1, &statement, nil) == SQLITE_OK)
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        let approvalIntact = sqlite3_column_text(statement, 0).map { String(cString: $0) } == "allowed"
        sqlite3_finalize(statement)
        #expect(approvalIntact)
        #expect(sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK)
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        #expect(sqlite3_column_int(statement, 0) == 3)
        sqlite3_finalize(statement)
        try consentSQL(paths, "DROP TRIGGER fail_consent")
        let recovered = try Store(paths: paths)
        #expect(try await recovered.setting("clipboard.follow_permission.peer") == "unset")
        #expect(try await recovered.setting("links.open_policy.peer") == "ask")
    }
    @Test func freshFutureAndCorruptInitialization() async throws {
        let fresh = try storeTestPaths(); defer { removeStoreTestPaths(fresh) }
        #expect(try await Store(paths: fresh).schemaVersion() == 4)
        let future = try storeTestPaths(); defer { removeStoreTestPaths(future) }
        try legacyConsentStore(future, version: 3)
        try consentSQL(future, "PRAGMA user_version=99")
        #expect(throws: AgentError.storage) { _ = try Store(paths: future) }
        let corrupt = try storeTestPaths(); defer { removeStoreTestPaths(corrupt) }
        try Data("not SQLite".utf8).write(to: corrupt.database)
        #expect(throws: AgentError.storage) { _ = try Store(paths: corrupt) }
    }
}
