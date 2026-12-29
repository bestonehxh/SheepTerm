import XCTest
@testable import SheepSync

/// Two (or three) Macs against one in-memory "Drive": the whole engine —
/// vault creation, joining, edits both ways, deletes, unreadable records,
/// failed uploads/applies, and a reset on another Mac — without Google.
@MainActor
final class SyncEngineTests: XCTestCase {
    final class MemorySecrets: SecretStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        func read(_ account: String) -> Data? { lock.withLock { items[account] } }
        func write(_ account: String, _ value: Data) -> Bool { lock.withLock { items[account] = value }; return true }
        func delete(_ account: String) -> Bool { lock.withLock { items[account] = nil }; return true }
        var accounts: Set<String> { lock.withLock { Set(items.keys) } }
    }

    final class FakeApp: SyncDataSource {
        var records: [String: Data] = [:]
        var unavailable: Set<String> = []
        var wantCloud: Set<String> = []
        var refuse: Set<String> = []
        var applied: [[String: Data?]] = []
        var joins: [Bool] = []
        /// Ids this app does not know: a change to one is dropped, not
        /// failed (an OLD build and a setting it does not list).
        var unknownIDs: Set<String> = []
        /// SheepTerm's settings since 6.1 (14): unavailable when missing, a
        /// deletion from the cloud never carried out, and (the fix) kept in
        /// step with that deletion.
        var settingsPrefix: String?
        var keepsOnRemoteDelete = true

        func syncSnapshot() -> SyncSnapshot {
            guard let prefix = settingsPrefix else {
                return SyncSnapshot(records: records, unavailable: unavailable, wantCloudCopy: wantCloud)
            }
            return SyncSnapshot(records: records, unavailable: unavailable, unavailablePrefixes: [prefix],
                                wantCloudCopy: wantCloud, keepOnRemoteDeletePrefixes: keepsOnRemoteDelete ? [prefix] : [])
        }

        /// Refuse a join outright (the app could not set its data aside).
        var refuseJoin = false

        func syncApply(_ changes: [String: Data?], firstJoin: Bool) -> SyncApplyResult {
            applied.append(changes)
            joins.append(firstJoin)
            if firstJoin, refuseJoin { return SyncApplyResult(failed: Set(changes.keys), refusedJoin: true) }
            var failed: Set<String> = []
            for (id, value) in changes {
                if refuse.contains(id) { failed.insert(id); continue }
                if unknownIDs.contains(id) { continue }
                if value == nil, let prefix = settingsPrefix, id.hasPrefix(prefix) { continue }
                records[id] = value
            }
            return SyncApplyResult(failed: failed)
        }

        subscript(_ id: String) -> String? {
            get { records[id].map { String(decoding: $0, as: UTF8.self) } }
            set { records[id] = newValue.map { Data($0.utf8) } }
        }
    }

    struct Mac {
        let engine: SyncEngine
        let app: FakeApp
        let secrets: MemorySecrets
        let config: SyncConfiguration
    }

    var drive: MemorySyncBackend!
    var dirs: [URL] = []

    override func setUp() async throws {
        drive = MemorySyncBackend()
    }

    override func tearDown() async throws {
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
    }

    private func makeMac(_ name: String, signedIn: Bool = true, dir: URL? = nil, secrets: MemorySecrets? = nil) -> Mac {
        let directory = dir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("sheepsync-test-\(UUID().uuidString)")
        dirs.append(directory)
        let config = SyncConfiguration(
            appName: "TestApp", google: GoogleClient(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil),
            keychainService: "unused", stateDirectory: directory, deviceName: name,
            debounce: .milliseconds(10), interval: .seconds(3600))
        let secrets = secrets ?? MemorySecrets()
        if signedIn { SyncEngine.setRefreshToken("refresh", in: secrets) }
        let drive = self.drive!
        let engine = SyncEngine(configuration: config, secrets: secrets, makeBackend: { _ in drive })
        let app = FakeApp()
        engine.dataSource = app
        return Mac(engine: engine, app: app, secrets: secrets, config: config)
    }

    private func vault(_ mac: Mac, create passphrase: String) async throws {
        await mac.engine.checkVault()
        XCTAssertEqual(mac.engine.phase, .needsNewPassphrase)
        try await mac.engine.createVault(passphrase: passphrase)
        XCTAssertEqual(mac.engine.phase, .ready)
        await mac.engine.syncNow()
    }

    private func join(_ mac: Mac, _ passphrase: String) async throws {
        await mac.engine.checkVault()
        XCTAssertEqual(mac.engine.phase, .needsPassphrase)
        try await mac.engine.unlock(passphrase: passphrase)
        await mac.engine.syncNow()
    }

    func testUnconfiguredBuildNeverLeavesNotConfigured() {
        let config = SyncConfiguration(appName: "X", google: GoogleClient(clientID: "", clientSecret: nil),
                                       keychainService: "x", stateDirectory: URL(fileURLWithPath: "/nonexistent"),
                                       deviceName: "M")
        let engine = SyncEngine(configuration: config, secrets: MemorySecrets(), makeBackend: { _ in MemorySyncBackend() })
        XCTAssertEqual(engine.phase, .notConfigured)
    }

    func testSignedOutBuildDoesNothing() async {
        let mac = makeMac("A", signedIn: false)
        XCTAssertEqual(mac.engine.phase, .signedOut)
        mac.app["hosts"] = "h"
        await mac.engine.syncNow()
        let files = await drive.files
        XCTAssertTrue(files.isEmpty, "nothing leaves the Mac before sign-in")
    }

    func testCloudHoldsOnlySealedData() async throws {
        let a = makeMac("A")
        a.app["pw:1"] = "hunter2-very-secret"
        a.app["hosts"] = "router-core-01"
        try await vault(a, create: "pass")
        let files = await drive.files
        XCTAssertEqual(Set(files.keys), ["sheepsync-vault-key.json", "testapp-sync.sealed"])
        for (_, data) in files {
            XCTAssertNil(data.range(of: Data("hunter2".utf8)))
            XCTAssertNil(data.range(of: Data("router-core".utf8)))
        }
    }

    func testSecondMacJoinsTakesTheCloudAndEditsFlowBothWays() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "A's hosts"
        a.app["pw:1"] = "secret1"
        try await vault(a, create: "pass")

        let b = makeMac("B")
        b.app["hosts"] = "fresh default"
        b.app["snippets"] = "B only"
        try await join(b, "pass")
        XCTAssertEqual(b.app["hosts"], "A's hosts", "joining takes the vault's copy")
        XCTAssertEqual(b.app["pw:1"], "secret1")
        XCTAssertEqual(b.app.joins, [true])

        // A sees B's snippet, and B's default never reached the cloud.
        await a.engine.syncNow()
        XCTAssertEqual(a.app["snippets"], "B only")
        XCTAssertEqual(a.app["hosts"], "A's hosts")

        // Edit on B → A.
        try await Task.sleep(for: .milliseconds(5))
        b.app["hosts"] = "B edited"
        await b.engine.syncNow()
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "B edited")

        // Delete on A → B.
        a.app["pw:1"] = nil
        await a.engine.syncNow()
        await b.engine.syncNow()
        XCTAssertNil(b.app["pw:1"])
        XCTAssertEqual(b.app.joins.last, false)
    }

    func testWrongPassphraseIsRefusedAndNothingChanges() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "right")
        let b = makeMac("B")
        b.app["hosts"] = "mine"
        await b.engine.checkVault()
        do {
            try await b.engine.unlock(passphrase: "wrong")
            XCTFail("unlocked with the wrong passphrase")
        } catch {
            XCTAssertEqual(error as? VaultCryptoError, .wrongPassphrase)
        }
        XCTAssertEqual(b.engine.phase, .needsPassphrase)
        XCTAssertEqual(b.app["hosts"], "mine")
    }

    func testSecondVaultCannotBeCreatedOverAnExistingOne() async throws {
        let a = makeMac("A")
        try await vault(a, create: "one")
        let b = makeMac("B")
        await b.engine.checkVault()
        do {
            try await b.engine.createVault(passphrase: "two")
            XCTFail("overwrote the vault key")
        } catch {
            XCTAssertEqual(error as? SyncEngineError, .vaultAlreadyExists)
        }
        XCTAssertEqual(b.engine.phase, .needsPassphrase)
    }

    func testUnreadableRecordIsNotDeletedEverywhere() async throws {
        let a = makeMac("A")
        a.app["pw:1"] = "s"
        try await vault(a, create: "p")
        // The Keychain item cannot be read this time.
        a.app.records["pw:1"] = nil
        a.app.unavailable = ["pw:1"]
        a.app.refuse = ["pw:1"]
        await a.engine.syncNow()
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertEqual(b.app["pw:1"], "s")
    }

    func testFailedUploadLeavesEverythingToTheNextSync() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "v1"
        try await vault(a, create: "p")
        a.app["hosts"] = "v2"
        await drive.setFailNextWrite()
        await a.engine.syncNow()
        XCTAssertNotNil(a.engine.lastError)
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertEqual(b.app["hosts"], "v2")
    }

    func testFailedApplyIsRetriedAndNeverPushesTheStaleValue() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "cloud"
        try await vault(a, create: "p")
        let b = makeMac("B")
        b.app["hosts"] = "stale"
        b.app.refuse = ["hosts"]
        try await join(b, "p")
        XCTAssertEqual(b.app["hosts"], "stale")
        XCTAssertNotNil(b.engine.lastError)
        // Still refused: B must not upload "stale" as a fresh edit.
        await b.engine.syncNow()
        // The warning names no platform (the engine runs on Windows too) and says what clears a stuck one.
        XCTAssertEqual(b.engine.lastError, SyncEngine.notAppliedWarning(count: 1))
        let text = SyncEngine.notAppliedWarning(count: 1)
        XCTAssertTrue(text.hasPrefix("1 item from the cloud could not be applied here"))
        XCTAssertFalse(text.contains("Mac"))
        XCTAssertTrue(text.contains("\nIf this keeps coming back, sign out of Google and sign in again."))
        XCTAssertTrue(SyncEngine.notAppliedWarning(count: 3).hasPrefix("3 items "))
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "cloud")
        b.app.refuse = []
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "cloud")
    }

    func testResetOnOneMacLocksTheOthersOut() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "old")
        let b = makeMac("B")
        try await join(b, "old")
        try await a.engine.resetVault()
        XCTAssertEqual(a.engine.phase, .needsNewPassphrase)
        try await a.engine.createVault(passphrase: "new")
        await a.engine.syncNow()
        // A's data is the new vault's content.
        let c = makeMac("C")
        try await join(c, "new")
        XCTAssertEqual(c.app["hosts"], "h")
        // B, still holding the old key, must stop and ask.
        b.app["hosts"] = "edit with old key"
        await b.engine.syncNow()
        XCTAssertEqual(b.engine.phase, .needsPassphrase)
        try await b.engine.unlock(passphrase: "new")
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "h", "a Mac re-joining a reset vault takes the cloud's copy")
    }

    func testPassphraseChangeKeepsTheDataReadable() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "old")
        try await a.engine.changePassphrase(current: "old", new: "new")
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        let b = makeMac("B")
        await b.engine.checkVault()
        do { try await b.engine.unlock(passphrase: "old"); XCTFail() } catch {}
        try await b.engine.unlock(passphrase: "new")
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "h")
    }

    func testRelaunchResumesReadyWithoutThePassphrase() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        let again = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        XCTAssertEqual(again.engine.phase, .ready)
        again.app["hosts"] = "h"
        again.app["snippets"] = "new"
        await again.engine.syncNow()
        XCTAssertEqual(again.app.applied.count, 0, "a relaunch is not a join")
    }

    /// Both secrets live in ONE Keychain item: one access prompt, not two,
    /// when the app's signature changes.
    func testSecretsShareOneKeychainItem() async throws {
        let a = makeMac("A")
        try await vault(a, create: "p")
        XCTAssertNotNil(SyncEngine.refreshToken(in: a.secrets))
        XCTAssertNotNil(SyncEngine.vaultKey(in: a.secrets))
        XCTAssertEqual(a.secrets.accounts, [SyncEngine.sessionAccount])
    }

    func testSignOutForgetsKeyAndTokenButNotTheData() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        await a.engine.signOut()
        XCTAssertEqual(a.engine.phase, .signedOut)
        XCTAssertNil(SyncEngine.refreshToken(in: a.secrets))
        XCTAssertNil(SyncEngine.vaultKey(in: a.secrets))
        XCTAssertEqual(a.app["hosts"], "h")
        let files = await drive.files
        XCTAssertEqual(files.count, 2, "the cloud copy is left for the other Macs")
    }

    /// Round 6: an edit made while signed out survives signing back in to
    /// the same vault (it used to be a join, and the cloud's older copy won).
    func testEditWhileSignedOutSurvivesSigningBackIn() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "v1"
        try await vault(a, create: "p")
        await a.engine.signOut()
        try await Task.sleep(for: .milliseconds(5))
        a.app["hosts"] = "edited while signed out"
        // Signing in again = a refresh token in the Keychain, same state dir.
        SyncEngine.setRefreshToken("r2", in: a.secrets)
        let again = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        again.app.records = a.app.records
        XCTAssertEqual(again.engine.phase, .checkingVault)
        try await join(again, "p")
        XCTAssertEqual(again.app["hosts"], "edited while signed out")
        XCTAssertEqual(again.app.joins.filter { $0 }.count, 0, "not a join")
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertEqual(b.app["hosts"], "edited while signed out")
    }

    // MARK: Regressions from the review (5.0 (7))

    /// Sign Out while Unlock was checking the passphrase: the unlock used to
    /// finish afterwards, write the key back and claim "ready" with no
    /// backend.
    func testSignOutDuringUnlockWins() async throws {
        let a = makeMac("A")
        try await vault(a, create: "p")
        let b = makeMac("B")
        await b.engine.checkVault()
        await drive.setDelays(read: .milliseconds(150), write: nil)
        let unlocking = Task { try await b.engine.unlock(passphrase: "p") }
        try await Task.sleep(for: .milliseconds(30))
        await b.engine.signOut()
        do { try await unlocking.value; XCTFail("unlock survived sign-out") } catch {
            XCTAssertEqual(error as? SyncEngineError, .superseded)
        }
        XCTAssertEqual(b.engine.phase, .signedOut)
        XCTAssertNil(SyncEngine.vaultKey(in: b.secrets))
    }

    /// Reset while a sync was uploading: the upload used to land after the
    /// delete, leaving old-key data the new vault could never open.
    func testResetDuringSyncLeavesNoOldKeyData() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "old")
        a.app["hosts"] = "h2"
        await drive.setDelays(read: nil, write: .milliseconds(150))
        let syncing = Task { await a.engine.syncNow() }
        try await Task.sleep(for: .milliseconds(30))
        try await a.engine.resetVault()
        await syncing.value
        await drive.setDelays(read: nil, write: nil)
        let files = await drive.files
        XCTAssertTrue(files.isEmpty, "reset must leave nothing behind: \(files.keys)")
        try await a.engine.createVault(passphrase: "new")
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        let c = makeMac("C")
        try await join(c, "new")
        XCTAssertNil(c.engine.lastError)
        XCTAssertEqual(c.app["hosts"], "h2")
    }

    /// A record unreadable here while the cloud deletes it: once readable
    /// again it used to look like a fresh re-creation and come back on
    /// every Mac.
    func testUnreadableRecordDeletedElsewhereDoesNotComeBack() async throws {
        let a = makeMac("A")
        a.app["pw:1"] = "s"
        try await vault(a, create: "p")
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertEqual(b.app["pw:1"], "s")
        // A deletes it.
        try await Task.sleep(for: .milliseconds(5))
        a.app["pw:1"] = nil
        await a.engine.syncNow()
        // B cannot read (or delete) it right now.
        let kept = b.app.records["pw:1"]
        b.app.records["pw:1"] = nil
        b.app.unavailable = ["pw:1"]
        b.app.refuse = ["pw:1"]
        await b.engine.syncNow()
        // Readable again.
        b.app.records["pw:1"] = kept
        b.app.unavailable = []
        b.app.refuse = []
        await b.engine.syncNow()
        XCTAssertNil(b.app["pw:1"], "the deletion reaches B once it can act on it")
        await a.engine.syncNow()
        XCTAssertNil(a.app["pw:1"], "and the record does not come back to A")
    }

    /// The app refusing a join (it could not set the old configuration
    /// aside) must stay a join on the next sync too — not be applied then
    /// without the safety copy.
    func testRefusedJoinStaysAJoin() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "cloud"
        try await vault(a, create: "p")
        let b = makeMac("B")
        b.app["hosts"] = "mine"
        b.app.refuseJoin = true
        try await join(b, "p")
        await b.engine.syncNow()
        XCTAssertEqual(b.app.joins, [true, true])
        XCTAssertEqual(b.app["hosts"], "mine")
        b.app.refuseJoin = false
        await b.engine.syncNow()
        XCTAssertEqual(b.app.joins.last, true)
        XCTAssertEqual(b.app["hosts"], "cloud")
    }

    /// Round 2: ONE record that keeps failing during the join (an orphan
    /// password) must not keep the Mac in join mode — each later sync would
    /// be another join that stamps local edits 0 and lets the cloud win.
    func testOneFailingRecordDoesNotKeepTheMacJoining() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "cloud"
        a.app["pw:orphan"] = "x"
        try await vault(a, create: "p")
        let b = makeMac("B")
        b.app.refuse = ["pw:orphan"]
        try await join(b, "p")
        XCTAssertEqual(b.app["hosts"], "cloud")
        try await Task.sleep(for: .milliseconds(5))
        b.app["hosts"] = "edited on B"
        await b.engine.syncNow()
        XCTAssertFalse(b.app.joins.dropFirst().contains(true), "no further joins: \(b.app.joins)")
        XCTAssertEqual(b.app["hosts"], "edited on B", "B's edit was not reverted")
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "edited on B")
    }

    /// A quarantined local copy takes the cloud's copy even when that is
    /// not newer than the last sync.
    func testWantCloudCopyRecovers() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "good"
        try await vault(a, create: "p")
        a.app.records["hosts"] = nil
        a.app.unavailable = ["hosts"]
        a.app.wantCloud = ["hosts"]
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "good")
    }

    /// An edit made while the upload was in flight must survive the apply
    /// that follows it, and reach the cloud on the next sync.
    func testEditDuringUploadIsNotOverwritten() async throws {
        let a = makeMac("A")
        a.app["x"] = "x1"
        try await vault(a, create: "p")
        let b = makeMac("B")
        try await join(b, "p")
        try await Task.sleep(for: .milliseconds(5))
        a.app["x"] = "x2"            // cloud will win x on B…
        await a.engine.syncNow()
        b.app["y"] = "y1"            // …while B uploads its own y
        await drive.setDelays(read: nil, write: .milliseconds(150))
        let syncing = Task { await b.engine.syncNow() }
        try await Task.sleep(for: .milliseconds(60))
        b.app["x"] = "typed on B during the upload"
        await syncing.value
        await drive.setDelays(read: nil, write: nil)
        XCTAssertEqual(b.app["x"], "typed on B during the upload")
        await b.engine.syncNow()
        await a.engine.syncNow()
        XCTAssertEqual(a.app["x"], "typed on B during the upload")
        XCTAssertEqual(a.app["y"], "y1")
    }

    /// After resetting here, unlocking a vault ANOTHER Mac created meanwhile
    /// is a join: this Mac's data must not overwrite that vault.
    func testUnlockingSomeoneElsesNewVaultAfterResetIsAJoin() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "A old"
        try await vault(a, create: "p")
        try await a.engine.resetVault()
        let b = makeMac("B")
        b.app["hosts"] = "B data"
        await b.engine.checkVault()
        try await b.engine.createVault(passphrase: "q")
        await b.engine.syncNow()
        do { try await a.engine.createVault(passphrase: "mine"); XCTFail() } catch {
            XCTAssertEqual(error as? SyncEngineError, .vaultAlreadyExists)
        }
        try await a.engine.unlock(passphrase: "q")
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "B data")
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "B data")
    }

    /// A data file left without a key file (a half-finished reset) is
    /// cleared by the next vault, not read as damaged forever.
    func testNewVaultClearsDebrisDataFile() async throws {
        await drive.overwrite("testapp-sync.sealed", Data("SSV1 junk from an old vault......".utf8))
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        XCTAssertNil(a.engine.lastError)
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertEqual(b.app["hosts"], "h")
    }

    /// Data sealed under another vault's key is never read as this vault's:
    /// nothing from it is applied, and (round 2) it is replaced as debris
    /// rather than reported as damaged forever.
    func testDataFromAnotherVaultIsRefused() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        let stolen = await drive.files["testapp-sync.sealed"]
        // A different vault in a different "account".
        let other = MemorySyncBackend()
        let c = SyncEngine(configuration: makeMac("C", signedIn: false).config, secrets: {
            let s = MemorySecrets(); SyncEngine.setRefreshToken("r", in: s); return s }(),
            makeBackend: { _ in other })
        let app = FakeApp()
        c.dataSource = app
        await c.checkVault()
        try await c.createVault(passphrase: "p")
        await other.overwrite("testapp-sync.sealed", stolen)
        await c.syncNow()
        XCTAssertNil(c.lastError)
        XCTAssertTrue(app.applied.isEmpty, "nothing from the other vault was applied")
        let replaced = await other.files["testapp-sync.sealed"]
        XCTAssertNotEqual(replaced, stolen)
    }

    /// "Lighter" sync: when nothing changed anywhere, a sync downloads
    /// nothing (only the version listing); a change on another Mac is still
    /// picked up.
    func testQuietSyncDownloadsNothing() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        await a.engine.syncNow()        // first sync after our own upload reads once
        let before = await drive.reads
        await a.engine.syncNow()
        await a.engine.syncNow()
        let after = await drive.reads
        XCTAssertEqual(after, before, "no downloads when nothing changed")
        let b = makeMac("B")
        try await join(b, "p")
        try await Task.sleep(for: .milliseconds(5))
        b.app["hosts"] = "from B"
        await b.engine.syncNow()
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "from B")
    }

    // MARK: Round-2 review

    /// Drive counts versions per file: a re-created key file can carry the
    /// version we cached. The cache must still see the reset.
    func testResetElsewhereSeenThroughTheVersionCache() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "old")
        let b = makeMac("B")
        try await join(b, "old")
        await b.engine.syncNow()                 // B's cache now holds the old key file
        try await a.engine.resetVault()
        try await a.engine.createVault(passphrase: "new")   // key file: new id, version 1 again
        b.app["hosts"] = "B edits with the old key"
        await b.engine.syncNow()
        XCTAssertEqual(b.engine.phase, .needsPassphrase)
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError, "A's new vault was not polluted by B")
    }

    /// Old-key data next to the new key file (a write racing a reset) is
    /// replaced, not "damaged" forever.
    func testForeignDataFileIsReplaced() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        let header = SyncEngine.dataMagic + Data("0123456789abcdef".utf8)
        await drive.overwrite("testapp-sync.sealed", header + Data(repeating: 7, count: 64))
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        let b = makeMac("B")
        try await join(b, "p")
        XCTAssertNil(b.engine.lastError)
        XCTAssertEqual(b.app["hosts"], "h")
    }

    /// A data file with no header at all is not silently replaced.
    func testHeaderlessDataFileIsAnErrorNotDebris() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        await drive.overwrite("testapp-sync.sealed", Data(repeating: 1, count: 80))
        await a.engine.syncNow()
        XCTAssertNotNil(a.engine.lastError)
        // Reset is the way out, and it must not leave that message behind.
        try await a.engine.resetVault()
        XCTAssertNil(a.engine.lastError, "a reset clears the old vault's error")
    }

    /// No sync may start while a reset is deleting the vault.
    func testNoSyncStartsDuringReset() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        await drive.setDelays(read: nil, write: nil, delete: .milliseconds(100))
        let resetting = Task { try await a.engine.resetVault() }
        try await Task.sleep(for: .milliseconds(30))
        a.app["hosts"] = "edited during reset"
        await a.engine.syncNow()
        try await resetting.value
        await drive.setDelays(read: nil, write: nil, delete: nil)
        let files = await drive.files
        XCTAssertTrue(files.isEmpty, "nothing written during the reset: \(files.keys)")
        try await a.engine.createVault(passphrase: "q")
        await a.engine.syncNow()
        let c = makeMac("C")
        try await join(c, "q")
        XCTAssertEqual(c.app["hosts"], "edited during reset", "the resetting Mac's data is the new vault")
    }

    /// Changing the passphrase after another Mac reset the vault must not
    /// re-wrap THAT vault under this Mac's new passphrase.
    func testChangePassphraseRefusesAForeignVault() async throws {
        let a = makeMac("A")
        try await vault(a, create: "same")
        let b = makeMac("B")
        try await join(b, "same")
        try await a.engine.resetVault()
        try await a.engine.createVault(passphrase: "same")
        do { try await b.engine.changePassphrase(current: "same", new: "mine!!!!"); XCTFail() } catch {
            XCTAssertEqual(error as? SyncEngineError, .superseded)
        }
        let c = makeMac("C")
        await c.engine.checkVault()
        try await c.engine.unlock(passphrase: "same")
    }

    // MARK: Round-3 review

    /// A join that could not apply a record (unreadable here, store busy)
    /// must still let the cloud win once it becomes readable — not upload
    /// this Mac's pre-join copy over the vault.
    func testJoinPendingRecordStillYieldsToTheCloud() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "cloud"
        try await vault(a, create: "p")
        let b = makeMac("B")
        let mine = Data("B's old hosts".utf8)
        b.app.unavailable = ["hosts"]
        b.app.refuse = ["hosts"]
        try await join(b, "p")
        // Readable again, still holding B's pre-join copy.
        b.app.unavailable = []
        b.app.refuse = []
        b.app.records["hosts"] = mine
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "cloud")
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "cloud", "the vault kept its copy")
        // And once joined, B's own edits sync normally.
        try await Task.sleep(for: .milliseconds(5))
        b.app["hosts"] = "B edits later"
        await b.engine.syncNow()
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "B edits later")
    }

    /// Change Passphrase refused while a reset is tearing the vault down.
    func testChangePassphraseRefusedDuringReset() async throws {
        let a = makeMac("A")
        try await vault(a, create: "old")
        await drive.setDelays(read: nil, write: nil, delete: .milliseconds(100))
        let resetting = Task { try await a.engine.resetVault() }
        try await Task.sleep(for: .milliseconds(30))
        do { try await a.engine.changePassphrase(current: "old", new: "newnewnew"); XCTFail() } catch {
            XCTAssertEqual(error as? SyncEngineError, .notReady)
        }
        try await resetting.value
        await drive.setDelays(read: nil, write: nil, delete: nil)
        let files = await drive.files
        XCTAssertTrue(files.isEmpty, "the old key file did not come back")
    }

    /// Round 5: during a join, a record readable at the snapshot that turns
    /// unreadable while the upload is in flight still yields to the cloud
    /// once readable again (it is not a known local edit).
    func testJoinRecordGoingUnreadableDuringUploadStillYields() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "cloud"
        try await vault(a, create: "p")
        let b = makeMac("B")
        b.app["hosts"] = "B pre-join"
        b.app["mine"] = "B only"          // makes B upload during the join
        await b.engine.checkVault()
        await drive.setDelays(read: nil, write: .milliseconds(150))
        // unlock starts the join sync itself (the periodic loop); do not
        // join it with another syncNow — that would add a second pass.
        try await b.engine.unlock(passphrase: "p")
        try await Task.sleep(for: .milliseconds(60))       // inside its upload
        let kept = b.app.records["hosts"]
        b.app.records["hosts"] = nil
        b.app.unavailable = ["hosts"]
        while b.engine.isSyncing { try await Task.sleep(for: .milliseconds(10)) }
        await drive.setDelays(read: nil, write: nil)
        b.app.unavailable = []
        // Readable again with what it held — unless a pass meanwhile already
        // brought the cloud's copy down over it.
        if b.app.records["hosts"] == nil { b.app.records["hosts"] = kept }
        await b.engine.syncNow()
        XCTAssertEqual(b.app["hosts"], "cloud")
        await a.engine.syncNow()
        XCTAssertEqual(a.app["hosts"], "cloud")
        XCTAssertEqual(a.app["mine"], "B only")
    }

    /// Round 7: Google revoking the grant ends like a Sign Out — no account
    /// shown, no vault key left in the Keychain.
    func testRevokedGrantCleansUpLikeSignOut() async throws {
        let a = makeMac("A")
        a.app["hosts"] = "h"
        try await vault(a, create: "p")
        await drive.setRevoked(true)
        await a.engine.syncNow()
        await drive.setRevoked(false)
        XCTAssertEqual(a.engine.phase, .signedOut)
        XCTAssertNil(a.engine.account)
        XCTAssertNil(SyncEngine.refreshToken(in: a.secrets))
        XCTAssertNil(SyncEngine.vaultKey(in: a.secrets))
        XCTAssertNotNil(a.engine.lastError)
    }

    // MARK: The ID token

    final class Account: GoogleAccountProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var _trouble: (any Error)?, _word: String? = "signed by Google"
        var trouble: (any Error)? { get { lock.withLock { _trouble } } set { lock.withLock { _trouble = newValue } } }
        var word: String? { get { lock.withLock { _word } } set { lock.withLock { _word = newValue } } }
        func token() async throws -> String { if let trouble { throw trouble }; return "a" }
        func invalidate() async {}
        func profile() async -> GoogleOAuth.Profile? { nil }
        func revoke() async {}
        func idToken() async -> String? { word }
    }
    /// A backend whose next listing waits for `go`, then finds the sign-in no longer valid.
    actor Stuck: SyncBackend {
        let inner = MemorySyncBackend()
        private(set) var isWaiting = false
        private var stuck = false, waiter: CheckedContinuation<Void, Never>?
        func stick() { stuck = true }
        func go() { waiter?.resume(); waiter = nil }
        func read(_ name: String) async throws -> Data? { try await inner.read(name) }
        func write(_ name: String, _ data: Data) async throws { try await inner.write(name, data) }
        func delete(_ name: String) async throws { try await inner.delete(name) }
        func versions(_ names: [String]) async throws -> [String: String] {
            guard stuck else { return try await inner.versions(names) }
            stuck = false; isWaiting = true
            await withCheckedContinuation { waiter = $0 }
            isWaiting = false
            throw SyncBackendError.notAuthorized
        }
    }
    private func signedIn(_ account: Account, _ drive: any SyncBackend, secrets: MemorySecrets) -> SyncEngine {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sheepsync-test-\(UUID().uuidString)")
        dirs.append(dir)
        return SyncEngine(configuration: SyncConfiguration(
            appName: "TestApp", google: GoogleClient(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil),
            keychainService: "unused", stateDirectory: dir, deviceName: "A", debounce: .milliseconds(10), interval: .seconds(3600)),
            secrets: secrets, transport: GoogleTransport(exchangeCode: { _, _, _, _ in throw GoogleOAuth.OAuthError.cancelled },
                                                         makeAccount: { _, _, _ in (account, drive) }))
    }

    /// A sign-in Google has ended is over here at once, with no vault open too; one Google cannot be asked about is not.
    func testWhoIsSignedInForAnotherService() async throws {
        let nobody = signedIn(Account(), drive, secrets: MemorySecrets())
        nobody.start(); let none = try await nobody.idToken(); XCTAssertNil(none)

        let account = Account(), secrets = MemorySecrets()
        SyncEngine.setRefreshToken("refresh", in: secrets)
        let engine = signedIn(account, drive, secrets: secrets)
        await engine.checkVault(); XCTAssertEqual(engine.phase, .needsNewPassphrase)
        let who = try await engine.idToken(); XCTAssertEqual(who, "signed by Google")
        for (trouble, word) in [(URLError(.timedOut), "x"), (nil, nil)] as [((any Error)?, String?)] {
            account.trouble = trouble; account.word = word
            do { _ = try await engine.idToken(); XCTFail("Google did not say") } catch {}
            XCTAssertEqual(engine.phase, .needsNewPassphrase); XCTAssertEqual(SyncEngine.refreshToken(in: secrets), "refresh"); XCTAssertNil(engine.lastError)
        }
        account.trouble = GoogleOAuth.OAuthError.invalidGrant
        let ended = try await engine.idToken(); XCTAssertNil(ended)
        XCTAssertEqual(engine.phase, .signedOut); XCTAssertNil(SyncEngine.refreshToken(in: secrets)); XCTAssertNotNil(engine.lastError)
    }

    /// Google's reply to a sign-in, once told to go.
    actor Slow { var asked: [CheckedContinuation<Void, Never>] = []; var count: Int { asked.count }; func wait() async { await withCheckedContinuation { asked.append($0) } }; func go(_ i: Int) { asked[i].resume() } }
    /// Cancel works to the end: also when the browser has answered and Google's own reply is still on its way. That one signs nobody in, and does not
    /// end the next sign-in either.
    func testCancelWhileGoogleIsStillToReply() async throws {
        let slow = Slow(), secrets = MemorySecrets(), dir = FileManager.default.temporaryDirectory.appendingPathComponent("sheepsync-test-\(UUID().uuidString)"); dirs.append(dir)
        let engine = SyncEngine(configuration: SyncConfiguration(
            appName: "TestApp", google: GoogleClient(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil),
            keychainService: "unused", stateDirectory: dir, deviceName: "A", debounce: .milliseconds(10), interval: .seconds(3600)), secrets: secrets,
            transport: GoogleTransport(exchangeCode: { _, code, _, _ in
                await slow.wait(); return GoogleOAuth.TokenResponse(accessToken: "a", expiresIn: 3600, refreshToken: "r " + code, email: code + "@x.y", picture: nil, scopes: nil)
            }, makeAccount: { [drive] _, _, _ in (Account(), drive) }))
        var pages: [URL] = []; engine.openURL = { pages.append($0) }
        func answer(_ i: Int, _ code: String) async throws {
            while pages.count <= i { try await Task.sleep(for: .milliseconds(5)) }
            let q = URLComponents(url: pages[i], resolvingAgainstBaseURL: false)!.queryItems!, v = { (n: String) in q.first { $0.name == n }!.value! }
            _ = try await URLSession.shared.data(from: URL(string: "\(v("redirect_uri"))?code=\(code)&state=\(v("state"))")!)
            while await slow.count <= i { try await Task.sleep(for: .milliseconds(5)) }
        }
        let first = Task { await engine.signIn() }; try await answer(0, "one"); XCTAssertEqual(engine.phase, .signingIn)
        engine.cancelSignIn(); XCTAssertEqual(engine.phase, .signedOut); XCTAssertNil(engine.lastError)
        let second = Task { await engine.signIn() }; while pages.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await slow.go(0); await first.value; XCTAssertEqual(engine.phase, .signingIn); XCTAssertNil(engine.account); XCTAssertNil(SyncEngine.refreshToken(in: secrets))
        try await answer(1, "two"); await slow.go(1); await second.value; XCTAssertEqual(engine.account, "two@x.y"); XCTAssertEqual(SyncEngine.refreshToken(in: secrets), "r two"); XCTAssertEqual(engine.phase, .needsNewPassphrase)
    }

    /// Google's page signs in with the Drive box left empty too: no vault can ever be read then. The reason is said, and signing out works.
    func testSignedInWithoutDriveSaysSoAndSignsOut() async throws {
        actor NoDrive: SyncBackend {
            func read(_ name: String) async throws -> Data? { throw SyncBackendError.http(403, "Request had insufficient authentication scopes.") }
            func versions(_ names: [String]) async throws -> [String: String] { throw SyncBackendError.http(403, "") }
            func write(_ name: String, _ data: Data) async throws {}
            func delete(_ name: String) async throws {}
        }
        for scopes in [["openid"], ["openid", GoogleOAuth.driveScope], nil] {
            let secrets = MemorySecrets(), dir = FileManager.default.temporaryDirectory.appendingPathComponent("sheepsync-test-\(UUID().uuidString)"); dirs.append(dir)
            let engine = SyncEngine(configuration: SyncConfiguration(
                appName: "TestApp", google: GoogleClient(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil),
                keychainService: "unused", stateDirectory: dir, deviceName: "A", debounce: .milliseconds(10), interval: .seconds(3600)), secrets: secrets,
                transport: GoogleTransport(exchangeCode: { _, _, _, _ in
                    GoogleOAuth.TokenResponse(accessToken: "a", expiresIn: 3600, refreshToken: "r", email: "a@x.y", picture: nil, scopes: scopes)
                }, makeAccount: { _, _, _ in (Account(), NoDrive()) }))
            engine.openURL = { url in
                let q = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!, v = { (n: String) in q.first { $0.name == n }!.value! }
                let back = URL(string: "\(v("redirect_uri"))?code=c&state=\(v("state"))")!
                Task { _ = try? await URLSession.shared.data(from: back) }
            }
            await engine.signIn(); XCTAssertEqual(engine.phase, .checkingVault)
            XCTAssertEqual(engine.lastError?.contains("was not allowed at sign-in"), scopes == ["openid"], engine.lastError ?? "-")
            XCTAssertEqual(engine.attention, .signInAgain)
            await engine.signOut(); XCTAssertEqual(engine.phase, .signedOut); XCTAssertNil(engine.lastError); XCTAssertNil(SyncEngine.refreshToken(in: secrets))
        }
    }

    /// Sign Out pressed twice while Google is slow to take it: the second one must not end the sign-in that came after the first.
    func testASecondSignOutLeavesTheNextSignInAlone() async throws {
        actor Leaving: GoogleAccountProtocol {
            let slow: Slow; init(_ s: Slow) { slow = s }
            func token() async throws -> String { "t" }; func invalidate() {}; func profile() async -> GoogleOAuth.Profile? { nil }; func revoke() async { await slow.wait() }
        }
        let slow = Slow(), secrets = MemorySecrets(), dir = FileManager.default.temporaryDirectory.appendingPathComponent("sheepsync-test-\(UUID().uuidString)"); dirs.append(dir)
        SyncEngine.setRefreshToken("old", in: secrets)
        let engine = SyncEngine(configuration: SyncConfiguration(
            appName: "TestApp", google: GoogleClient(clientID: "1-x.apps.googleusercontent.com", clientSecret: nil),
            keychainService: "unused", stateDirectory: dir, deviceName: "A", debounce: .milliseconds(10), interval: .seconds(3600)), secrets: secrets,
            transport: GoogleTransport(exchangeCode: { _, _, _, _ in
                GoogleOAuth.TokenResponse(accessToken: "a", expiresIn: 3600, refreshToken: "new", email: "b@x.y", picture: nil, scopes: nil)
            }, makeAccount: { [drive] _, _, _ in (Leaving(slow), drive!) }))
        engine.openURL = { url in
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!, v = { (n: String) in q.first { $0.name == n }!.value! }
            let back = URL(string: "\(v("redirect_uri"))?code=c&state=\(v("state"))")!
            Task { _ = try? await URLSession.shared.data(from: back) }
        }
        let first = Task { await engine.signOut() }, second = Task { await engine.signOut() }
        while await slow.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await slow.go(0); while engine.phase != .signedOut { try await Task.sleep(for: .milliseconds(5)) }
        await engine.signIn(); XCTAssertEqual(engine.phase, .needsNewPassphrase)
        await slow.go(1); await first.value; await second.value
        XCTAssertEqual(engine.phase, .needsNewPassphrase); XCTAssertEqual(engine.account, "b@x.y"); XCTAssertEqual(SyncEngine.refreshToken(in: secrets), "new")
    }

    /// The sync in flight finds out too, later: by then somebody may have signed in again, and that sign-in stays.
    func testAnEndedSignInWaitsForTheSyncInFlight() async throws {
        let account = Account(), stuck = Stuck(), secrets = MemorySecrets()
        SyncEngine.setRefreshToken("refresh", in: secrets)
        let engine = signedIn(account, stuck, secrets: secrets), app = FakeApp()
        app["hosts"] = "h"; engine.dataSource = app
        await engine.checkVault(); try await engine.createVault(passphrase: "p"); await engine.syncNow()
        await stuck.stick()
        let round = Task { await engine.syncNow() }
        while await !stuck.isWaiting { await Task.yield() }
        account.trouble = GoogleOAuth.OAuthError.invalidGrant
        var isOver = false
        let asked = Task { let t = try await engine.idToken(); isOver = true; return t }
        try await Task.sleep(for: .milliseconds(50)); XCTAssertFalse(isOver, "the round is still out there")
        await stuck.go()
        let none = try await asked.value; XCTAssertNil(none); await round.value
        XCTAssertEqual(engine.phase, .signedOut); XCTAssertFalse(engine.isSyncing)
    }

    // MARK: A setting an older build deletes

    private func settingsMac(_ name: String) -> Mac {
        let mac = makeMac(name)
        mac.app.settingsPrefix = "setting:"
        return mac
    }

    /// The B / C / old-Mac replay through whole engines. An old build that
    /// does not list `setting:plan` joins and uploads its deletion; C syncs
    /// it — its follow-up pass, the one that used to send the untouched P1
    /// back up as a new edit, never reaches the cloud (C went offline); B
    /// edits to P2; C syncs again. C used to upload stale P1 stamped then,
    /// over B's P2, on every Mac.
    func testAnOldBuildsSettingDeletionDoesNotPutAStaleValueOverANewerEdit() async throws {
        let id = "setting:plan"
        let a = settingsMac("A")
        a.app[id] = "P1"
        try await vault(a, create: "p")
        let b = settingsMac("B")
        try await join(b, "p")
        let c = settingsMac("C")
        try await join(c, "p")
        XCTAssertEqual(b.app[id], "P1")
        XCTAssertEqual(c.app[id], "P1")

        let old = makeMac("Old")
        old.app.unknownIDs = [id]
        try await join(old, "p")
        await old.engine.syncNow()
        XCTAssertNil(old.app[id], "the old build never holds it")

        try await Task.sleep(for: .milliseconds(5))
        await drive.setFailNextWrite()
        await c.engine.syncNow()
        await drive.setFailNextWrite(false)
        XCTAssertEqual(c.app[id], "P1", "an old build never deletes a setting here")
        XCTAssertNil(c.engine.lastError, "a kept deletion is no failure to warn about")

        try await Task.sleep(for: .milliseconds(5))
        b.app[id] = "P2"
        await b.engine.syncNow()
        try await Task.sleep(for: .milliseconds(5))
        await c.engine.syncNow()
        XCTAssertEqual(c.app[id], "P2", "B's newer edit reaches C")
        await b.engine.syncNow()
        XCTAssertEqual(b.app[id], "P2", "and is not overwritten by C's stale copy")

        // A real edit on C after all this still goes everywhere.
        try await Task.sleep(for: .milliseconds(5))
        c.app[id] = "P3"
        await c.engine.syncNow()
        await b.engine.syncNow()
        XCTAssertEqual(b.app[id], "P3")
    }

    /// Quiet twins. With the old build's deletion in the cloud, new Macs
    /// keep their value and sync round after round without uploading (each
    /// used to send it back every round). With no old build, idle rounds
    /// upload nothing and one edit is one upload.
    func testSettingsStayIdleWithAndWithoutAnOldBuildsDeletion() async throws {
        let id = "setting:plan"
        let a = settingsMac("A")
        a.app[id] = "P1"
        try await vault(a, create: "p")
        let b = settingsMac("B")
        try await join(b, "p")
        let c = settingsMac("C")
        try await join(c, "p")

        var before = await drive.writes
        for mac in [a, b, c, a, b, c] { await mac.engine.syncNow() }
        var after = await drive.writes
        XCTAssertEqual(after, before, "two idle rounds, no old build: zero uploads")

        try await Task.sleep(for: .milliseconds(5))
        b.app[id] = "P2"
        before = await drive.writes
        for mac in [b, a, c] { await mac.engine.syncNow() }
        after = await drive.writes
        XCTAssertEqual(after - before, 1, "one edit, one upload")
        XCTAssertEqual(a.app[id], "P2")
        XCTAssertEqual(c.app[id], "P2")

        let old = makeMac("Old")
        old.app.unknownIDs = [id]
        try await join(old, "p")
        await old.engine.syncNow()
        before = await drive.writes
        for mac in [a, b, c, a, b, c] { await mac.engine.syncNow() }
        after = await drive.writes
        XCTAssertEqual(after, before, "the old build's deletion makes no Mac upload")
        for mac in [a, b, c] {
            XCTAssertEqual(mac.app[id], "P2", "\(mac.config.deviceName) keeps its value")
            XCTAssertNil(mac.engine.lastError)
        }
    }

    // MARK: The unchanged round (6.1 (62))

    private func stateStamp(_ mac: Mac) -> SyncEngine.FileStamp? {
        SyncEngine.fileStamp(mac.config.stateDirectory.appendingPathComponent("sync-state.json"))
    }
    private func note(_ mac: Mac) -> SyncEngine.LastSyncNote? {
        (try? Data(contentsOf: mac.config.stateDirectory.appendingPathComponent("sync-last.json")))
            .flatMap { try? SyncEngine.decoder.decode(SyncEngine.LastSyncNote.self, from: $0) }
    }

    /// A round that changes nothing does not rewrite sync-state.json; the
    /// time goes to sync-last.json and a relaunch still shows it.
    func testUnchangedRoundWritesNoState() async throws {
        let a = makeMac("A")
        for i in 0..<50 { a.app["host:\(i)"] = "router-\(i)" }
        try await vault(a, create: "pass")
        await a.engine.syncNow()                       // settled: the first rounds wrote the state
        let stateFile = a.config.stateDirectory.appendingPathComponent("sync-state.json")
        let before = try Data(contentsOf: stateFile)
        let stamp = stateStamp(a)
        let firstTime = a.engine.lastSync
        try await Task.sleep(for: .milliseconds(20))
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        XCTAssertEqual(stateStamp(a), stamp, "an unchanged round leaves sync-state.json alone")
        XCTAssertEqual(try Data(contentsOf: stateFile), before)
        XCTAssertGreaterThan(a.engine.lastSync!, firstTime!)
        // The state file holds whole seconds (ISO 8601), and so does the note.
        func seconds(_ date: Date?) -> Int? { date.map { Int($0.timeIntervalSince1970) } }
        XCTAssertEqual(seconds(note(a)?.lastSync), seconds(a.engine.lastSync))
        // Relaunched: the time of the last round, as before this change.
        let again = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        XCTAssertEqual(seconds(again.engine.lastSync), seconds(a.engine.lastSync))

        // An edit: the whole state again, and the note goes with it.
        a.app["host:7"] = "edited"
        await a.engine.syncNow()
        XCTAssertNotEqual(stateStamp(a), stamp, "a changed shadow is written")
        XCTAssertNil(note(a), "the whole state carries the time; no note may outlive it")
        let afterEdit = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        XCTAssertEqual(seconds(afterEdit.engine.lastSync), seconds(a.engine.lastSync))
    }

    /// The skip trusts only the file it wrote itself: gone, replaced or
    /// touched → the next round writes the whole state again.
    func testStateFileChangedUnderTheEngineIsRewritten() async throws {
        let a = makeMac("A")
        a.app["host:1"] = "one"
        try await vault(a, create: "pass")
        await a.engine.syncNow()
        let stateFile = a.config.stateDirectory.appendingPathComponent("sync-state.json")
        let mine = try Data(contentsOf: stateFile)

        try FileManager.default.removeItem(at: stateFile)
        await a.engine.syncNow()
        XCTAssertNotNil(stateStamp(a), "a deleted state file is written again")

        // Another writer put an older copy back.
        var old = try SyncEngine.decoder.decode(SyncLocalState.self, from: mine)
        old.shadow = [:]
        try SyncEngine.encoder.encode(old).write(to: stateFile, options: .atomic)
        await a.engine.syncNow()
        let restored = try SyncEngine.decoder.decode(SyncLocalState.self, from: try Data(contentsOf: stateFile))
        XCTAssertEqual(restored.shadow?.keys.sorted(), ["host:1"], "the engine's own state replaces it, as before")

        // Touched in place (same bytes, new time).
        let stamp = stateStamp(a)
        try await Task.sleep(for: .milliseconds(20))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: stateFile.path)
        await a.engine.syncNow()
        XCTAssertNotEqual(stateStamp(a), stamp)
    }

    /// Quiet twin of the above, across a sign-out: the first round after
    /// signing back in may skip only what this engine wrote — and every
    /// whole-state write (sign-out writes one) resets what it trusts.
    func testSignOutAndInStillSyncsAndSaves() async throws {
        let a = makeMac("A")
        a.app["host:1"] = "one"
        try await vault(a, create: "pass")
        await a.engine.signOut()
        XCTAssertEqual(a.engine.phase, .signedOut)
        a.app["host:2"] = "two"
        SyncEngine.setRefreshToken("refresh", in: a.secrets)
        let back = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        back.app.records = a.app.records
        if back.engine.phase == .ready {
            await back.engine.syncNow()
        } else {
            try await join(back, "pass")
        }
        await back.engine.syncNow()
        XCTAssertNil(back.engine.lastError)
        let saved = try SyncEngine.decoder.decode(SyncLocalState.self, from: try Data(contentsOf: a.config.stateDirectory.appendingPathComponent("sync-state.json")))
        XCTAssertEqual(saved.shadow?.keys.sorted(), ["host:1", "host:2"])
    }
}

// MARK: Restore = join (6.2 (7), the owner: "This Mac only")
//
// A restore on one Mac replaced its files wholesale. Read as edits, the
// difference from the last sync went up as deletions and rolled every other
// Mac back — their Keychain passwords included. `markForJoin` makes the next
// round JOIN what was replaced: the cloud's copy wins where it has one, what
// only the backup has is added, nothing is read as deleted.
extension SyncEngineTests {
    /// Two Macs on one vault, both holding the same four records.
    private func twoSyncedMacs() async throws -> (Mac, Mac) {
        let a = makeMac("A")
        a.app["host:1"] = "sw1"
        a.app["host:2"] = "sw2"
        a.app["credential:1"] = "admin"
        a.app["password:1"] = "secret"
        try await vault(a, create: "pass")
        let b = makeMac("B")
        try await join(b, "pass")
        XCTAssertEqual(b.app.records, a.app.records)
        return (a, b)
    }

    private static let restoreScopes = ["hosts:order", "group:", "host:", "credential:", "password:", "key:"]

    func testRestoreJoinSendsNoDeletionAndKeepsTheCloudsCopy() async throws {
        let (a, b) = try await twoSyncedMacs()
        // B edits sw1 after the backup was taken.
        try await Task.sleep(for: .milliseconds(5))
        b.app["host:1"] = "sw1 renamed on B"
        await b.engine.syncNow()

        // A restores an old backup: sw1 in its old shape, sw2 / the credential
        // / its password missing, and a host only the backup has.
        XCTAssertNotNil(a.engine.markForJoin(Self.restoreScopes))
        a.app.records = ["host:1": Data("sw1 from the backup".utf8), "host:9": Data("only in the backup".utf8)]
        await a.engine.syncNow()
        XCTAssertNil(a.engine.lastError)
        XCTAssertNil(a.engine.pendingJoinScopes, "a landed round consumes the mark")

        await b.engine.syncNow()
        XCTAssertEqual(b.app["host:2"], "sw2", "restore: nothing the backup lacked was deleted on the other Mac")
        XCTAssertEqual(b.app["credential:1"], "admin")
        XCTAssertEqual(b.app["password:1"], "secret", "restore: no password deleted on the other Mac")
        XCTAssertEqual(b.app["host:1"], "sw1 renamed on B", "restore: a record in both keeps the cloud's copy")
        XCTAssertEqual(b.app["host:9"], "only in the backup", "restore: a record only in the backup is uploaded")
        XCTAssertFalse(b.app.applied.contains { $0.values.contains { $0 == nil } }, "restore: no deletion reached B at all")

        // A ends with the cloud's copy plus what only the backup had.
        XCTAssertEqual(a.app.records, b.app.records)
        XCTAssertEqual(a.app["password:1"], "secret")

        // And afterwards edits and deletions flow as usual again.
        try await Task.sleep(for: .milliseconds(5))
        a.app["host:9"] = nil
        await a.engine.syncNow()
        await b.engine.syncNow()
        XCTAssertNil(b.app["host:9"], "after the join, a real deletion still syncs")
    }

    func testRestoreJoinSurvivesAFailedRoundAndARelaunch() async throws {
        let (a, b) = try await twoSyncedMacs()
        XCTAssertNotNil(a.engine.markForJoin(Self.restoreScopes))
        a.app.records = ["host:9": Data("only in the backup".utf8)]
        // The upload fails: the round throws, nothing is consumed.
        await drive.setFailNextWrite()
        await a.engine.syncNow()
        XCTAssertNotNil(a.engine.lastError)
        XCTAssertEqual(a.engine.pendingJoinScopes, Self.restoreScopes.sorted(), "a failed round keeps the mark")
        // Quit and relaunch before the next round (offline, the passphrase
        // asked …): the mark is on disk.
        let relaunched = makeMac("A", dir: a.config.stateDirectory, secrets: a.secrets)
        relaunched.app.records = a.app.records
        XCTAssertEqual(relaunched.engine.pendingJoinScopes, Self.restoreScopes.sorted(), "the mark survives a relaunch")
        XCTAssertEqual(relaunched.engine.phase, .ready)
        await relaunched.engine.syncNow()
        XCTAssertNil(relaunched.engine.lastError)
        XCTAssertNil(relaunched.engine.pendingJoinScopes)
        await b.engine.syncNow()
        XCTAssertEqual(b.app["host:1"], "sw1")
        XCTAssertEqual(b.app["password:1"], "secret")
        XCTAssertEqual(b.app["host:9"], "only in the backup")
        XCTAssertEqual(relaunched.app["host:2"], "sw2", "the restored Mac gets back what the cloud has")
    }

    func testRestoreJoinMarkMadeDuringARoundIsNotClearedByIt() async throws {
        let (a, b) = try await twoSyncedMacs()
        try await Task.sleep(for: .milliseconds(5))
        a.app["host:5"] = "new before the restore"   // makes the round upload
        await drive.setDelays(read: nil, write: .milliseconds(150))
        let round = Task { await a.engine.syncNow() }
        try await Task.sleep(for: .milliseconds(50))
        // The restore lands while that round is on the network.
        XCTAssertNotNil(a.engine.markForJoin(Self.restoreScopes))
        a.app.records = ["host:1": Data("sw1 from the backup".utf8)]
        await round.value
        await drive.setDelays(read: nil, write: nil)
        XCTAssertEqual(a.engine.pendingJoinScopes, Self.restoreScopes.sorted(),
                       "a round that read the files from before the restore leaves the mark for the next one")
        await a.engine.syncNow()
        XCTAssertNil(a.engine.pendingJoinScopes)
        await b.engine.syncNow()
        XCTAssertEqual(b.app["host:2"], "sw2")
        XCTAssertEqual(b.app["password:1"], "secret")
        XCTAssertEqual(b.app["host:5"], "new before the restore")
    }

    func testWithdrawnJoinMarkLeavesSyncAsBefore() async throws {
        let (a, b) = try await twoSyncedMacs()
        guard let mark = a.engine.markForJoin(Self.restoreScopes) else { return XCTFail("mark not saved") }
        a.engine.withdrawJoinMark(mark)
        XCTAssertNil(a.engine.pendingJoinScopes, "a rolled-back restore takes its mark back")
        // Unmarked (Sync's ordinary rule, unchanged): a deletion here syncs.
        try await Task.sleep(for: .milliseconds(5))
        a.app["host:2"] = nil
        await a.engine.syncNow()
        await b.engine.syncNow()
        XCTAssertNil(b.app["host:2"])
    }

    func testJoinMarkOnAMacThatNeverSyncedStoresNothing() async throws {
        let a = makeMac("A", signedIn: false)
        XCTAssertNotNil(a.engine.markForJoin(Self.restoreScopes), "Sync off: the restore goes ahead")
        XCTAssertNil(a.engine.pendingJoinScopes, "Sync off: nothing remembered, nothing to join")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.config.stateDirectory.appendingPathComponent("sync-state.json").path))
    }

    func testJoinScopeMatching() {
        let scopes = ["hosts:order", "host:", "setting:terminalFontSize"]
        XCTAssertTrue(SyncEngine.inJoinScope("host:ABC", scopes))
        XCTAssertTrue(SyncEngine.inJoinScope("hosts:order", scopes))
        XCTAssertTrue(SyncEngine.inJoinScope("setting:terminalFontSize", scopes))
        XCTAssertFalse(SyncEngine.inJoinScope("setting:terminalFontSizeX", scopes), "an exact scope is exact")
        XCTAssertFalse(SyncEngine.inJoinScope("hosts:order2", scopes))
        XCTAssertFalse(SyncEngine.inJoinScope("snippet:1", scopes))
    }
}
