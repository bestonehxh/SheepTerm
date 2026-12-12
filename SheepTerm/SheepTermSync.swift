import AppKit
import Combine
import Foundation
import SheepSync

/// SheepTerm's side of SheepSync (Settings → Sync): which records go to the
/// cloud, and how a record that comes back is written here. Everything about
/// Google, the vault and merging lives in `Packages/SheepSync`.
///
/// Records (ids are part of the vault format — never rename one):
/// - one per group, host, credential and snippet, plus an order record per
///   file (`SyncRecordCodec`) — so edits to different entries on two Macs
///   both survive. Changes from the cloud are put back together into the
///   file, which then goes through the SAME checks a backup restore does
///   (`BackupManager.validate` + `sanitize`: decodes, no secret fields in
///   credentials, names cleaned) before it is written.
/// - `password:<credential uuid>` — the Keychain password of a credential.
/// - `key:<credential uuid>` — a credential's SSH key + passphrase (6.1).
/// - `setting:<key>` — the settings Backup carries, minus the ones that
///   belong to one Mac's screen (`localOnlySettings`).
///
/// Not synced, on purpose: recents (this Mac's history), history.json,
/// session logs, ~/.ssh/known_hosts (OpenSSH's file, shared with other tools).
///
/// Off until the user signs in: the engine makes no network call before that.
@MainActor
final class SheepTermSync: SyncDataSource {
    static let shared = SheepTermSync()

    let engine: SyncEngine
    /// Settings that describe this Mac's window, not the user's preferences.
    static let localOnlySettings: Set<String> = [
        "collapsedGroups", "collapsedHostSections", "openSubgroups", "sidebarWidth", "TSMLanguageIndicatorEnabled",
        // 6.2 (10): this Mac's light/dark, and its "use without Sync" — the
        // other platforms do not know either key yet.
        "appAppearance", "syncUseLocally",
        // Show Sidebar at Launch: this Mac's window, like sidebarWidth.
        "sidebarAtLaunch",
        // Keep Sidebar Open: this Mac's window too.
        "sidebarStaysOpen",
        // The sidebar's level bars: this Mac's look, like its width.
        "sidebarGroupColors",
        // A RAM trade for THIS machine (CLAUDE.md), not a preference.
        "scrollbackLines",
        // A security opt-in: turning it on for one Mac must not turn it on
        // for every Mac.
        "allowOSC52ClipboardWrite",
    ]

    private var subscriptions = Set<AnyCancellable>()
    /// True while a cloud change is being written here, so the stores'
    /// own change notifications do not schedule a pointless sync of it.
    private var applying = false
    private var lastActivationSync = Date.distantPast
    /// The synced settings as last seen, so a defaults change that is NOT
    /// one of them (a window frame, the sidebar width) schedules nothing.
    private var lastSettings: [String: Data] = [:]
    /// hosts.json records as the CLOUD last gave them (`syncApply`), by id.
    /// `syncSnapshot` hands the engine these bytes for a record that only
    /// differs from this copy's in the shape an older build writes
    /// (`SyncPolicy.presentAcrossBuilds`) — otherwise two builds on one
    /// vault re-upload the same group to each other forever. In memory only:
    /// after a relaunch the first round uploads this shape once more and the
    /// next one settles.
    private var cloudHostRecords: [String: Data] = [:]
    /// For each record in `cloudHostRecords`: the parent this copy gave the
    /// group when that cloud copy was applied (record id → group id; absent =
    /// top level). A local parent that differs is a move made here since —
    /// uploaded, never swapped for the parent-less cloud bytes.
    private var hostRecordParentAtApply: [String: String] = [:]
    /// Last round's split of each file, by its exact bytes (`syncSnapshot`).
    private var decomposed = SyncRecordCodec.DecomposeMemo()

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        // A Desktop-app client cannot sign in without its secret (Google
        // refuses the code exchange), and a public clone builds without
        // Secrets.xcconfig: then Sync is "not available", not a Sign In
        // button that fails half-way.
        let secret = (info["SheepSyncGoogleClientSecret"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let id = SyncPolicy.usableClientID(id: info["SheepSyncGoogleClientID"] as? String ?? "", secret: secret)
        let client = GoogleClient(clientID: id, clientSecret: secret)
#if DEBUG
        // Debug builds only: SHEEPTERM_SYNC_ENDPOINTS=http://127.0.0.1:<port> points every Google URL at Tools/fake-google-share.py
        // (loopback only). Compiled out of Release, so no shipped app can be redirected.
        if let raw = ProcessInfo.processInfo.environment["SHEEPTERM_SYNC_ENDPOINTS"], let url = URL(string: raw),
           url.scheme == "http", url.host == "127.0.0.1" {
            GoogleOAuth.endpointBase = url
        }
#endif
        // Sync's session (refresh token + vault key) lives in the same
        // one-item PasswordVault as the host passwords: one Keychain prompt
        // per update for everything, not one more for Sync.
        engine = SyncEngine(configuration: SyncConfiguration(
            appName: "SheepTerm", google: client, keychainService: "Bestchaan.SheepTerm",
            stateDirectory: BackupManager.baseDirectory, deviceName: ShareCodec.deviceName),
            secrets: VaultSecretStore(), makeBackend: { GoogleDriveBackend(account: $0) })
        engine.openURL = { NSWorkspace.shared.open($0) }
#if DEBUG
        // Debug builds only: SHEEPTERM_SYNC_OPEN=fetch follows the (loopback fake) authorization URL with URLSession instead of opening the
        // user's browser. Never used for anything but http://127.0.0.1.
        if ProcessInfo.processInfo.environment["SHEEPTERM_SYNC_OPEN"] == "fetch" {
            engine.openURL = { url in
                guard url.scheme == "http", url.host == "127.0.0.1" else { return }
                Task { _ = try? await URLSession.shared.data(from: url) }
            }
        }
#endif
        engine.dataSource = self
    }

    /// From `applicationDidFinishLaunching`.
    func start() {
        let model = AppModel.shared
        let changed: () -> Void = { [weak self] in
            guard let self, !self.applying else { return }
            self.engine.noteLocalChange()
        }
        model.store.$groups.dropFirst().sink { _ in changed() }.store(in: &subscriptions)
        model.credentialStore.$credentials.dropFirst().sink { _ in changed() }.store(in: &subscriptions)
        model.snippetStore.$snippets.dropFirst().sink { _ in changed() }.store(in: &subscriptions)
        lastSettings = Self.syncedSettings()
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.applying else { return }
                let now = Self.syncedSettings()
                guard now != self.lastSettings else { return }
                self.lastSettings = now
                self.engine.noteLocalChange()
            }
            .store(in: &subscriptions)
        // Coming back to the app is when another Mac's edits are most likely
        // waiting — at most once a minute.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self, Date().timeIntervalSince(self.lastActivationSync) > 60 else { return }
                self.lastActivationSync = Date()
                Task { await self.engine.syncNow() }
            }
            .store(in: &subscriptions)
        engine.start()
    }

    /// Runs `body` once this launch's first sync is done — after the attempt
    /// either way (offline, a failure: `syncNow` returns, `body` runs). Signed
    /// in with the vault not open yet (checking, the passphrase asked): once
    /// it opens and a pass ran — a join takes the cloud's copy, so deciding
    /// before it would be undone (Fable round 14). Not set up, signed out, or
    /// a new vault (nothing in the cloud yet): at once.
    func afterFirstSync(_ body: @escaping @MainActor () -> Void) {
        let phase = engine.phase
        switch SyncPolicy.firstSyncWait(ready: phase == .ready,
                                        vaultPending: phase == .checkingVault || phase == .needsPassphrase || phase == .signingIn) {
        case .now:
            body()
        case .afterPass:
            Task { @MainActor in
                await engine.syncNow()
                body()
            }
        case .whenPhaseChanges:
            withObservationTracking { _ = engine.phase } onChange: { [weak self] in
                Task { @MainActor in self?.afterFirstSync(body) }
            }
        }
    }

    // MARK: Restore

    /// Signed in to Sync (whatever the vault's state): the restore alert says
    /// what Sync will do with the restored data.
    var isSignedIn: Bool { engine.phase != .notConfigured && engine.phase != .signedOut }

    /// Called by `BackupManager.restore` BEFORE it writes anything: the next
    /// round joins what the restore replaces (`SyncPolicy.restoreJoinScopes`)
    /// instead of uploading it as edits and deletions. Kept on disk until a
    /// round lands, signed in or not (sign-out keeps the shadow that would
    /// otherwise read the restore as deletions). nil = the mark could not be
    /// saved: nothing may be restored. Else a closure that takes the mark
    /// back, for a restore that failed and was rolled back.
    func markRestoreForJoin(settingKeys: Set<String>) -> (@MainActor () -> Void)? {
        let scopes = SyncPolicy.restoreJoinScopes(settingKeys: settingKeys, synced: Self.syncedSettingKeys)
        guard let mark = engine.markForJoin(scopes) else { return nil }
        return { [engine] in engine.withdrawJoinMark(mark) }
    }

    // MARK: Records out

    func syncSnapshot() -> SyncSnapshot {
        var records: [String: Data] = [:]
        var unavailable: Set<String> = []
        var unavailablePrefixes: [String] = []
        var wantCloud: [String] = []
        for family in SyncRecordCodec.families {
            // Quarantined at launch, or no file and an empty store: what is
            // here is not the user's data — take ALL of the family from the
            // cloud. Missing under a full store, unreadable, holding unsaved
            // changes, or not splittable (two entries on one id): NEVER read
            // as deletions, which would delete every entry everywhere.
            let url = BackupManager.baseDirectory.appendingPathComponent(family.file)
            let data = try? Data(contentsOf: url)
            // The split of the same bytes as last round is last round's
            // (`DecomposeMemo`); whether it may be used is decided right here.
            let split = data.flatMap { storeMatchesDisk(family.file, $0) ? decomposed.records($0, as: family) : nil }
            switch SyncPolicy.familyRead(quarantined: quarantined(family.file),
                                         fileExists: FileManager.default.fileExists(atPath: url.path),
                                         storeEmpty: storeIsEmpty(family.file), readableAndSaved: split != nil) {
            case .wantCloud: wantCloud += family.prefixes
            case .unavailable: unavailablePrefixes += family.prefixes
            case .records: records.merge(split ?? [:]) { a, _ in a }
            }
        }
        // A group record an older build wrote keeps ITS bytes while this copy
        // only differs in shape — see `cloudHostRecords`.
        SyncPolicy.presentAcrossBuilds(&records, lastApplied: cloudHostRecords, parentAtApply: hostRecordParentAtApply)
        let credentials = AppModel.shared.credentialStore
        let passwords = SyncPolicy.passwordRecords(
            listTrusted: credentials.isTrusted, listFileReadable: records[SyncRecordCodec.credentials.order] != nil,
            credentialIDs: credentials.credentials.map(\.id), password: { Keychain.passwordWithoutPrompt(for: $0) })
        records.merge(passwords.records) { a, _ in a }
        unavailable.formUnion(passwords.unavailable)
        unavailablePrefixes += passwords.unavailablePrefixes
        let keys = SyncPolicy.keyRecords(
            listTrusted: credentials.isTrusted, listFileReadable: records[SyncRecordCodec.credentials.order] != nil,
            credentialsWithKey: credentials.credentials.filter { $0.publicKey != nil }.map(\.id),
            key: { Keychain.keyDataWithoutPrompt(for: $0) })
        records.merge(keys.records) { a, _ in a }
        unavailable.formUnion(keys.unavailable)
        unavailablePrefixes += keys.unavailablePrefixes
        for (key, data) in Self.syncedSettings() {
            records["setting:\(key)"] = data
        }
        for key in Self.syncedSettingKeys where records["setting:\(key)"] == nil {
            unavailable.insert("setting:\(key)")
        }
        // A setting this build does not list (a newer build's) is never read
        // as deleted (6.1 (14)): applied, it is not written here, so the next
        // look would not see it and upload a deletion — an older Mac wiping a
        // newer one's setting from every Mac. A listed setting with a value is
        // a record above, so this prefix covers only the missing ones, which
        // were unavailable already.
        unavailablePrefixes.append("setting:")
        // …so a setting's deletion in the cloud only ever comes from an older
        // build (one that does not list the key), and `syncApply` never
        // carries it out. The engine leaves it in the cloud and keeps the
        // value here in step with it — without this the untouched value read
        // as a fresh edit on the next sync and went up over a newer one from
        // another Mac, every round.
        return SyncSnapshot(records: records, unavailable: unavailable, unavailablePrefixes: unavailablePrefixes,
                            wantCloudPrefixes: wantCloud, keepOnRemoteDeletePrefixes: ["setting:"])
    }

    private func storeIsEmpty(_ name: String) -> Bool {
        let model = AppModel.shared
        switch name {
        case "hosts.json": return model.store.groups.isEmpty
        case "credentials.json": return model.credentialStore.credentials.isEmpty
        case "snippets.json": return model.snippetStore.snippets.isEmpty
        default: return false
        }
    }

    private func quarantined(_ name: String) -> Bool {
        let model = AppModel.shared
        switch name {
        case "hosts.json": return model.store.hostsQuarantined
        case "credentials.json": return !model.credentialStore.isTrusted
        case "snippets.json": return model.snippetStore.quarantinedSinceLoad
        default: return false
        }
    }

    static var syncedSettingKeys: [String] {
        BackupManager.settingKeys.filter { !localOnlySettings.contains($0) }
    }

    /// The synced settings as record bytes (also what the defaults observer
    /// compares, so only a change to one of THESE schedules a sync).
    static func syncedSettings() -> [String: Data] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let settings = BackupManager.currentSettings()
        var out: [String: Data] = [:]
        for key in syncedSettingKeys {
            // A value pinned on an updater is not the user's: not a record
            // (unavailable, never a deletion — §20), so another Mac's own
            // choice still comes down (Fable round 19).
            if OptimizationPlan.isPinned(key, .standard) { continue }
            if let value = settings[key], let data = try? encoder.encode(value) { out[key] = data }
        }
        return out
    }

    /// True when the store's in-memory list is what the file holds — i.e.
    /// nothing is waiting to be saved. Compared after decoding both sides
    /// the same way, so a file written by an older build (other formatting,
    /// fields since added) still counts as matching.
    private func storeMatchesDisk(_ name: String, _ data: Data) -> Bool {
        let model = AppModel.shared
        switch name {
        case "hosts.json":
            // The flag first: the store normalises headings in memory at
            // load and lets the file catch up on the next edit, so memory and
            // disk can differ with nothing unsaved. A set flag whose content
            // turns out identical (an assignment that changed nothing) is not
            // "unsaved" either.
            return !model.store.hasUnsavedGroups
                || SyncPolicy.sameContent([HostGroup].self, disk: data, memory: model.store.groups)
        case "credentials.json":
            return model.credentialStore.isTrusted
                && SyncPolicy.sameContent([Credential].self, disk: data, memory: model.credentialStore.credentials)
        case "snippets.json":
            return SyncPolicy.sameContent([Snippet].self, disk: data, memory: model.snippetStore.snippets,
                                          decode: { try SnippetCodec.decode($0) })
        default:
            return false
        }
    }

    // MARK: Records in

    func syncApply(_ changes: [String: Data?], firstJoin: Bool) -> SyncApplyResult {
        applying = true
        defer { applying = false }
        // Nothing remembered outlives an apply (a join included) — not needed
        // for correctness (the memo is keyed on the bytes), but no reason to
        // keep a copy of files about to be rewritten.
        decomposed.reset()
        var failed: Set<String> = []

        if firstJoin {
            // The cloud is about to replace this Mac's configuration: set it
            // aside first, exactly as a restore does. No snapshot, no apply
            // (and the engine stays in join mode, so the next try asks again).
            do { _ = try BackupManager.snapshotCurrent() } catch {
                NSLog("SheepTerm sync: could not set the configuration aside (%@) — not applying", error.localizedDescription)
                return SyncApplyResult(failed: Set(changes.keys), refusedJoin: true)
            }
        }

        // 1. Files: this Mac's entries with the cloud's changes laid over
        //    them, put back together, checked like a restore, written.
        //    Each file on its own, so one bad file does not hold back the
        //    others.
        var wroteFiles: Set<String> = []
        for family in SyncRecordCodec.families {
            let ids = changes.keys.filter { family.owns($0) }
            guard !ids.isEmpty else { continue }
            let url = BackupManager.baseDirectory.appendingPathComponent(family.file)
            let isQuarantined = quarantined(family.file)
            let current = try? Data(contentsOf: url)
            // An empty base is only right when the snapshot asked for the
            // WHOLE family from the cloud (quarantined, or no file and an
            // empty store). A file that vanished under a store still holding
            // entries — or one that exists but could not be read — is left
            // alone.
            if current == nil, !SyncPolicy.mayApplyWithoutFile(
                quarantined: isQuarantined, fileExists: FileManager.default.fileExists(atPath: url.path),
                storeEmpty: storeIsEmpty(family.file)) {
                failed.formUnion(ids)
                continue
            }
            // Never over a file whose store has changes it could not save:
            // they would be thrown away by the reload below. (A quarantined
            // file is the exception: the cloud copy is the recovery.)
            if !isQuarantined, let current, !storeMatchesDisk(family.file, current) {
                failed.formUnion(ids)
                continue
            }
            do {
                // The base is what is here: the file as it is (for a
                // quarantined family, only what was made since the quarantine
                // — kept), nothing for a missing one (the cloud then brings
                // everything it has).
                var merged = try SyncPolicy.applyBase(current: current) { try SyncRecordCodec.decompose($0, as: family) }
                for id in ids {
                    if let value = changes[id] ?? nil { merged[id] = value } else { merged[id] = nil }
                }
                var composed = try SyncRecordCodec.compose(merged, as: family)
                if family.file == "hosts.json" {
                    // A group record from a build before nested groups has no
                    // `parentID`; `sanitize` below would write the gap as
                    // `null` (a deliberate top level) and flatten the subgroup
                    // here. The parent this copy knows goes in first.
                    var parents: [String: String] = [:]
                    for group in AppModel.shared.store.groups {
                        if let parent = group.parentID { parents[group.id.uuidString] = parent.uuidString }
                    }
                    composed = SyncPolicy.fillKnownParents(composed: composed, parents: parents)
                    // …and a saved split's layout, dropped by a build that does not know it.
                    var splits: [String: Data] = [:]
                    for host in AppModel.shared.store.groups.flatMap(\.hosts) {
                        if let split = host.split, let data = try? JSONEncoder().encode(split) { splits[host.id.uuidString] = data }
                    }
                    composed = SyncPolicy.fillKnownSplits(composed: composed, splits: splits)
                }
                var payload = BackupManager.Payload(format: BackupManager.currentFormat, app: "sync", created: Date(),
                                                    device: "", files: [family.file: composed], settings: [:])
                try BackupManager.validate(payload)
                _ = try BackupManager.sanitize(&payload)
                guard let clean = payload.files[family.file] else { throw CocoaError(.fileReadCorruptFile) }
                if family.file == "hosts.json" {
                    let applied = SyncPolicy.recordParents(inFile: clean)
                    for id in ids {
                        if let value = changes[id] ?? nil { cloudHostRecords[id] = value } else { cloudHostRecords[id] = nil }
                        hostRecordParentAtApply[id] = cloudHostRecords[id] == nil ? nil : applied[id]
                    }
                }
                if clean == current { continue }
                try Self.backUpBeforeOverwrite(url)
                try clean.write(to: url, options: .atomic)
                wroteFiles.insert(family.file)
            } catch {
                NSLog("SheepTerm sync: %@ from the cloud not applied: %@", family.file, error.localizedDescription)
                failed.formUnion(ids)
            }
        }

        // 2. Settings — only keys on the list, only values of a known type.
        var wroteSettings = false
        let decoder = JSONDecoder()
        for (id, change) in changes where id.hasPrefix("setting:") {
            let key = String(id.dropFirst("setting:".count))
            guard Self.syncedSettingKeys.contains(key) else { continue }
            if let data = change, let value = try? decoder.decode(BackupManager.Setting.self, from: data) {
                // Clamped into the range the app enforces locally (a
                // NaN has nothing to clamp to: not applied, counted failed).
                guard let bounded = value.boundedObject(forKey: key) else { failed.insert(id); continue }
                UserDefaults.standard.set(bounded, forKey: key)
                // Only the key written: a setting the user changed meanwhile
                // must still look changed to the defaults observer.
                // A value still the pin is not a record (`syncedSettings` skips
                // it): remembering it would only make the next look see a change.
                if !OptimizationPlan.isPinned(key, .standard) { lastSettings[key] = data }
                wroteSettings = true
            } else if change != nil {
                failed.insert(id)
            }
            // A deletion (an older build's) is not carried out: no setting is
            // ever removed from the cloud's say-so. The engine only sends one
            // for a setting with no value here (`keepOnRemoteDeletePrefixes`).
        }

        if !wroteFiles.isEmpty || wroteSettings { AppModel.shared.reloadAfterRestore(files: wroteFiles) }

        // 3. Passwords, after the credential list they belong to — and only
        //    for a credential that list names: a password with no
        //    credential is an orphan nothing can reach (it is retried once
        //    the list that names it has arrived).
        let known = Set(AppModel.shared.credentialStore.credentials.map(\.id))
        let trusted = AppModel.shared.credentialStore.isTrusted
        let listFailed = failed.contains { SyncRecordCodec.credentials.owns($0) }
        for (id, change) in changes where id.hasPrefix(SyncPolicy.passwordPrefix) {
            guard let uuid = UUID(uuidString: String(id.dropFirst(SyncPolicy.passwordPrefix.count))) else { continue }
            switch SyncPolicy.passwordAction(uuid, isDelete: change == nil, listTrusted: trusted, known: known,
                                             listFailedThisRound: listFailed) {
            case .write:
                guard let data = change ?? nil, let password = String(data: data, encoding: .utf8),
                      Keychain.setPasswordWithoutPrompt(password, for: uuid) else { failed.insert(id); continue }
            case .delete:
                if !Keychain.deletePasswordWithoutPrompt(for: uuid) { failed.insert(id) }
            case .skip:
                continue
            case .retry:
                failed.insert(id)
            }
        }
        // 4. SSH keys (6.1): the passwords' rules, against the credentials
        //    that still say they carry a key — a key removed on another Mac
        //    (its credential's publicKey now nil) is deleted here too, not
        //    left behind in the vault.
        let knownWithKey = Set(AppModel.shared.credentialStore.credentials.filter { $0.publicKey != nil }.map(\.id))
        for (id, change) in changes where id.hasPrefix(SyncPolicy.keyPrefix) {
            guard let uuid = UUID(uuidString: String(id.dropFirst(SyncPolicy.keyPrefix.count))) else { continue }
            switch SyncPolicy.passwordAction(uuid, isDelete: change == nil, listTrusted: trusted, known: knownWithKey,
                                             listFailedThisRound: listFailed) {
            case .write:
                guard let data = change ?? nil, Keychain.setKeyDataWithoutPrompt(data, for: uuid) else { failed.insert(id); continue }
            case .delete:
                if !Keychain.deleteKeyWithoutPrompt(for: uuid) { failed.insert(id) }
            case .skip:
                continue
            case .retry:
                failed.insert(id)
            }
        }
        return SyncApplyResult(failed: failed)
    }

    /// The stores' own rule for overwriting a file: copy it beside the old
    /// .bak and swap, and refuse to write when that copy fails — a file that
    /// cannot be copied is usually one that cannot be READ, and writing over
    /// it would destroy the only copy.
    private static func backUpBeforeOverwrite(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let backup = url.appendingPathExtension("bak")
        let staging = url.appendingPathExtension("bak.tmp")
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.copyItem(at: url, to: staging)
            _ = try FileManager.default.replaceItemAt(backup, withItemAt: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }
}
/// SheepSync's secret store, kept in the vault under the same account names
/// SheepSync's own `SecretStore` used (`sheepsync.<account>`), so a session
/// saved before 5.0 (14) is moved in on first use like a host password.
nonisolated struct VaultSecretStore: SecretStoring {
    func read(_ account: String) -> Data? {
        PasswordVault.shared.value(for: "sheepsync.\(account)", interactive: true)
    }
    @discardableResult
    func write(_ account: String, _ value: Data) -> Bool {
        PasswordVault.shared.set(value, for: "sheepsync.\(account)", interactive: true)
    }
    @discardableResult
    func delete(_ account: String) -> Bool {
        PasswordVault.shared.remove("sheepsync.\(account)", interactive: true)
    }
}
