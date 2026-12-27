import SwiftUI

/// Edits an existing host in place (right-click → Edit Host…).
struct HostEditSheet: View {
    @EnvironmentObject var model: AppModel
    /// Observed explicitly: `credentials` is @Published on CredentialStore,
    /// not on AppModel, so observing `model` alone never redraws this list.
    /// It looked fine only because every interaction happened to touch some
    /// local @State as well.
    @ObservedObject private var credentialStore = AppModel.shared.credentialStore
    @Environment(\.dismiss) private var dismiss

    let original: Host

    @State private var name: String
    @State private var address: String
    @State private var port: String
    @State private var username: String
    @State private var password = ""
    @State private var credentialSelection: UUID?
    @State private var cipherMode: CipherMode
    @State private var agentForward: Bool
    @State private var disablePaging: Bool
    @State private var noLog: Bool
    @State private var jumpHostID: UUID?
    /// The "Via jump host" field: a saved host's `user@address` while
    /// `jumpHostID` is set, else the typed bastion (`Host.jumpSpec`).
    @State private var jumpText: String
    @State private var vendor: Vendor
    @State private var baud: Int
    /// Port forwards (5.0 (49)), in the order shown; `forwardDraft` is the
    /// open add form (nil = closed). See `PortForwardSpec`.
    @State private var forwards: [PortForwardSpec]
    @State private var forwardDraft: ForwardDraft?
    /// The Advanced settings are shown. Starts open when the host already
    /// has one set (`Host.hasAdvancedSettings`).
    @State private var showAdvanced: Bool
    @State private var authMethod: SSHAuthMethod
    @State private var isJumpServer: Bool
    /// A Jump Server's Reaches (6.1), written to the groups on Save.
    @State private var reaches: Set<UUID>
    /// Reaches ▸ New Host… (6.0 (28)): a new Add Host opens behind it after Save.
    @State private var addBehind = false
    @State private var environment: HostEnvironment?
    @State private var sshBadge: SSHBadge?
    /// The SSH label in the badge menu (6.0 (35)): SSH / Server / Docker / Cloud.
    private var badgeChoice: Binding<HostType> {
        Binding(get: { HostKindSwitch.type(kind: .ssh, jump: false, badge: sshBadge) },
                set: { sshBadge = $0.sshBadge })
    }
    /// The SSH | Jump tabs under the title (6.1 (10), as in Add Host): shown
    /// while Jump Servers is on (or the host already is one). One hop only
    /// (Fable round 5): a host that itself goes through a jump host cannot
    /// be one — every host it reached would fail.
    private var offersJump: Bool {
        original.kind == .ssh
            && ((OptimizationPlan.Feature.isOn(.jumpServers) && jumpHostID == nil && jumpText.isEmpty) || isJumpServer)
    }
    private var kindTab: Binding<HostType> {
        Binding(get: { isJumpServer ? .jump : .ssh }, set: { isJumpServer = $0 == .jump })
    }
    /// Whether the Port field has been typed in during this edit. See
    /// `parsedPort`.
    @State private var portEdited = false
    /// The same question for the Username field. See `effectiveUsername`.
    @State private var usernameEdited = false

    private static let baudRates = ConsoleBaud.rates
    /// Console ports on network gear are 9600 8N1 out of the box — Cisco,
    /// Aruba, Huawei and Juniper all ship that way.
    private static let defaultBaud = 9600
    /// The six common rates, plus this host's own if it is something else.
    /// A picker that cannot show the value it is editing is a picker that
    /// changes it.
    private var baudChoices: [Int] {
        Self.baudRates.contains(baud) ? Self.baudRates : (Self.baudRates + [baud]).sorted()
    }

    init(host: Host) {
        original = host
        _name = State(initialValue: host.name)
        _address = State(initialValue: host.address)
        _port = State(initialValue: String(host.port))
        _username = State(initialValue: host.username)
        // A credentialID that no longer resolves (the credential was deleted
        // while the hosts.json write of `clearCredentialID` failed, or the
        // file arrived by sync/restore with the reference already dead) would
        // seed the picker with a tag that matches no row — the picker rendered
        // BLANK and Save wrote the dead id straight back. Normalize to nil:
        // the form says "None (enter manually)" honestly, the manual fields
        // show, and Save stops persisting the reference.
        _credentialSelection = State(initialValue:
            host.credentialID.flatMap { id in
                AppModel.shared.credentialStore.credential(for: id) == nil ? nil : id
            })
        _authMethod = State(initialValue: host.authMethod ?? .automatic)
        _isJumpServer = State(initialValue: host.isJumpServer == true)
        _environment = State(initialValue: host.environment)
        _sshBadge = State(initialValue: host.sshBadge)
        _reaches = State(initialValue: AppModel.shared.store.reaches(of: host.id))
        _cipherMode = State(initialValue: host.cipherMode ?? .auto)
        _agentForward = State(initialValue: host.agentForward ?? false)
        _disablePaging = State(initialValue: host.disablePaging ?? false)
        _noLog = State(initialValue: host.skipsLog)
        // An id naming this host itself was never followed (`JumpTarget
        // .resolve`): shown as None rather than as an error.
        let jumpID = host.jumpHostID == host.id ? nil : host.jumpHostID
        _jumpHostID = State(initialValue: jumpID)
        if let jumpID {
            let bastion = AppModel.shared.store.groups.flatMap(\.hosts).first { $0.id == jumpID }
            _jumpText = State(initialValue: bastion.map {
                JumpHostRow.text(for: $0, credentials: AppModel.shared.credentialStore)
            } ?? "")
        } else {
            _jumpText = State(initialValue: host.jumpSpecValue ?? "")
        }
        _vendor = State(initialValue: host.highlightVendor)
        _forwards = State(initialValue: host.forwardSpecs)
        _showAdvanced = State(initialValue: host.hasAdvancedSettings)
        #if DEBUG
        // Screenshot runs only: SHEEPTERM_DEBUG_FORWARD_DRAFT=1 opens the add form, half filled.
        if ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_FORWARD_DRAFT"] == "1" {
            _forwardDraft = State(initialValue: ForwardDraft(kind: .local, listenPort: "8444", host: "198.51.100.7", targetPort: "443"))
        }
        #endif
        // A host whose stored baud is not one this picker offers showed a
        // BLANK picker, and Save wrote the bad value straight back, so the
        // advice "edit the host and pick a baud rate" led nowhere.
        //
        // The first fix fell back to 9600 whenever the value was not one of
        // the six offered — which quietly broke the hosts it was meant to
        // help. 1200 on old gear and 921600 on a modern USB-serial adapter are
        // perfectly good rates that `Host.serialBaudRange` accepts and this
        // picker does not list; opening the host to change its NAME rewrote
        // the baud to 9600 on save, and the next console session came up as
        // garbage. So the fallback now applies only to a value that is
        // genuinely unusable; anything inside the accepted range is kept and
        // shown (see `baudChoices`).
        let stored = host.kind == .serial ? host.port : Self.defaultBaud
        _baud = State(initialValue: Host.serialBaudRange.contains(stored) ? stored : Self.defaultBaud)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Host")
                .font(.headline)
            if offersJump {
                HStack {
                    Spacer(minLength: 0)
                    Picker("", selection: kindTab) {
                        Text(HostTypeMenu.label(.ssh)).tag(HostType.ssh)
                        Text(HostTypeMenu.label(.jump)).tag(HostType.jump)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 0)
                }
            }

            // Explanations are tooltips (`.help`), not captions under the
            // controls: the user found the form cluttered (2026-10-08).
            Form {
                HStack(spacing: 8) {
                    // An SSH host's badge (6.0 (35)): SSH / SRV / DCK / CLD, same menu as Add Host;
                    // a Jump Server's JMP, fixed (its tab is above).
                    if original.kind == .ssh, isJumpServer {
                        HostTypeBadge(type: .jump)
                    } else if original.kind == .ssh, HostType.sshLabels(keeping: sshBadge).count > 1 {
                        HostTypeMenu(selection: badgeChoice, types: HostType.sshLabels(keeping: sshBadge))
                    }
                    TextField("Name", text: $name)
                }
                    .formRow("Name")
                if hasTCPEndpoint {
                    TextField("Host / IP", text: $address)
                        .formRow("Host / IP")
                    if let addressError {
                        Text(addressError)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.destructive)
                    }
                    TextField("Port", text: $port)
                        .formRow("Port")
                        .onChange(of: port) { portEdited = true }
                    if parsedPort == nil {
                        Text("Port must be 1-65535")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.destructive)
                    }
                }
                if hasLogin {
                    if original.kind == .ssh { AuthMethodRow(method: $authMethod)
                        .onChange(of: authMethod) { _, method in
                            if method == .agent { credentialSelection = nil }
                            if method == .key, let id = credentialSelection,
                               model.credentialStore.credential(for: id)?.publicKey == nil { credentialSelection = nil }
                            // Key with nothing picked: the first credential that has one
                            // (6.0 (46), Fable: a blank popup saved a host that could not log in).
                            if method == .key, credentialSelection == nil {
                                credentialSelection = AuthMethodRow.credentials(model.credentialStore.credentials, for: .key).first?.id
                            }
                        } }
                    if authMethod != .agent {
                        FormPopup(selection: $credentialSelection,
                                  items: (authMethod == .key ? [] : [.option(String(localized: "None (enter manually)"), nil)])
                                      + AuthMethodRow.credentials(model.credentialStore.credentials, for: authMethod).map {
                                      .option($0.menuLabel, $0.id)
                                  })
                            .formRow("Credential")
                        if authMethod == .key, AuthMethodRow.credentials(model.credentialStore.credentials, for: .key).isEmpty {
                            Text("No credential has a key yet — Hosts ▸ Credentials…")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.destructive)
                        }
                    }
                    if authMethod == .agent {
                        TextField("Username", text: $username)
                            .formRow("Username")
                            .onChange(of: username) { usernameEdited = true }
                    } else if authMethod == .key {
                        EmptyView()
                    } else if let credential = selectedCredential {
                        // Shown, not hidden. While this field was hidden the
                        // form saved the host's OLD username beside the NEW
                        // credential — a host called `admin` connecting as
                        // admin with auditor's password, because the password
                        // is looked up by credential id and the name came from
                        // the host. The two halves of one identity now travel
                        // together, and the name that will be saved is on
                        // screen while the choice is being made.
                        LabeledContent {
                            Text(effectiveUsername.isEmpty ? "—" : effectiveUsername)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: SheetLayout.fieldWidth, alignment: .leading)
                        } label: {
                            SheetLabel("Username")
                        }
                        .help("Comes from “\(credential.name)” — a credential's username and its password are one login. Pick “None (enter manually)” to type a different name.")
                    } else {
                        TextField("Username", text: $username)
                            .formRow("Username")
                            .onChange(of: username) { usernameEdited = true }
                        RevealableSecureField(title: "Password", text: $password)
                            .formRow("Password")
                            .help("Passwords live in the Keychain — filling this saves it as a new credential for this host.")
                    }
                } else if original.kind == .serial {
                    TextField("Device path", text: $address)
                        .formRow("Device path")
                    FormPopup(selection: $baud, items: baudChoices.map { .option(String($0), $0) })
                        .formRow("Baud rate")
                }
                if original.kind == .ssh, isJumpServer {
                    ReachesRow(reaches: $reaches, groups: model.store.groups, addBehind: $addBehind)
                } else if !original.kind.isRemoteDesktop, OptimizationPlan.Feature.isOn(.deviceFamilies) {
                FormPopup(selection: $vendor, items: Vendor.allCases.map { .option($0.localizedLabel, $0) })
                    .formRow("Device family")
                    .help("Picks the highlight rules. Auto colours only what every device shares — addresses, masks, MACs, VLAN ids, up/down. Naming the family adds its port names and reads its state words the way that platform means them.")
                }
                // Shown while the Feature is on, or to clear a tag already set.
                if OptimizationPlan.Feature.isOn(.environmentTags) || environment != nil {
                    EnvironmentRow(environment: $environment)
                }
                if !original.kind.isRemoteDesktop {
                    Toggle("Don't Log", isOn: $noLog)
                        .help("This host never writes a session log, even with Log Sessions to File on.")
                }
                if original.kind == .ssh {
                    // Shown only for a family with a pager-off command
                    // (5.0 (59), the user: a greyed row under Auto or FortiOS
                    // was clutter). A saved `true` is kept either way.
                    if vendor.disablePagingCommand != nil, !isJumpServer {
                        Toggle("No Paging", isOn: $disablePaging)
                            .help(disablePagingCaption)
                    }
                    // The connection plumbing most hosts never change (the
                    // user, 2026-10-25: the form was too busy) — behind Advanced.
                    AdvancedToggle(isOn: $showAdvanced)
                }
                if advancedShown {
                    if original.kind == .ssh {
                        FormPopup(selection: $cipherMode, items: CipherMode.allCases.map { .option($0.label, $0) })
                            .formRow("Cipher mode")
                        Toggle("Forward SSH agent", isOn: $agentForward)
                            .help("Lets this host use your local ssh-agent keys to hop onward. Only enable it for hosts you trust — root there can use the socket while you are connected.")
                        // 6.1: the path is set on the Jump Server or a group;
                        // a host's own one shows only so it can be changed.
                        if jumpHostID != nil || !jumpText.isEmpty {
                            JumpHostRow(text: $jumpText, jumpHostID: $jumpHostID,
                                        candidates: jumpCandidates,
                                        render: { JumpHostRow.text(for: $0, credentials: credentialStore) })
                        }
                        if let jumpError {
                            Text(jumpError)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.destructive)
                        }
                        PortForwardsRow(forwards: $forwards, draft: $forwardDraft)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: SheetLayout.width)
        .sheepSheetChrome()
        .noAutoFill()
        // A credential deleted while the sheet is open (Credentials, Sync):
        // the pick goes back to None, as GroupCredentialSheet's does — never
        // a blank popup over a dead id.
        .onChange(of: credentialStore.credentials) { _, credentials in
            credentialSelection = HostFormPlan.liveSelection(credentialSelection, in: credentials)
        }
        .onAppear {
            // Only when this sheet can show a password field. Editing a
            // serial host is Name + Device path — taking the user's input
            // source away there just stops them naming a switch in Thai.
            guard hasLogin else { return }
            AuthPrompt.forceASCIIKeyboard()
        }
    }

    /// SSH and telnet: a host name and a TCP port. Telnet has no login of
    /// its own (the device asks in the stream), so it stops there.
    private var hasTCPEndpoint: Bool { original.kind == .ssh || original.kind == .telnet || original.kind.isRemoteDesktop }
    /// Kinds that log in with a user and a password of ours: they share the credential rows.
    private var hasLogin: Bool { original.kind == .ssh || original.kind.isRemoteDesktop }

    /// the SSH connect needs a TCP port — reject values it can't
    /// represent instead of trapping at connect time.
    private var parsedPort: Int? {
        let trimmed = port.trimmingCharacters(in: .whitespacesAndNewlines)
        // A `:port` in the Host field stands in for an empty Port field, and
        // beats one the user has not touched — first touch wins, and keeps
        // winning, the same as `effectiveUsername`. `portEdited`, not "the
        // value still equals the original": someone who deliberately retypes
        // the port they already had should win, and comparing values cannot
        // tell that apart from never having touched the field.
        guard let value = Int(trimmed), (1...65535).contains(value) else {
            return trimmed.isEmpty ? splitAddress?.port : nil
        }
        if let fromAddress = splitAddress?.port, !portEdited { return fromAddress }
        return value
    }

    // Every field is trimmed of newlines as well as spaces: .whitespaces
    // alone keeps the newline a paste out of a spreadsheet cell carries, and
    // a name with one in it draws as a two-line sidebar row while a username
    // with one fails authentication looking identical to a good one.
    private var trimmedName: String {
        // The STORE's pass, not just a trim (ARCHITECTURE said Edit Host went
        // through `sanitizedName`; it did not): a pasted U+2028 is not
        // whitespace to `trimmingCharacters`, and a single-line row draws it
        // as a line break — the host showed as its first line only.
        ConfigurationHygiene.cleanedName(name)
    }

    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Host field, split the way Quick Connect splits it. This comment
    /// used to say "same rule as ConnectParser" while the code below only
    /// looked for whitespace — two doors with different rules, exactly what
    /// the parser was introduced to stop. Pasting `10.0.0.1:2222` here saved
    /// that whole string as the address and every later connect failed as an
    /// unreadable DNS error.
    ///
    /// nil = the text is not a usable target; `addressError` names why.
    private var splitAddress: (host: String, port: Int?, user: String?)? {
        // SSH only. A serial device path is a PATH, and while `/dev/cu.*`
        // almost never carries an "@" or a ":", "almost never" is not a reason
        // to run a target parser over it.
        guard hasTCPEndpoint else { return (trimmedAddress, nil, nil) }
        // A link of this kind (`ssh://admin@10.0.0.1:2222`) is the host in it.
        guard let raw = ConnectParser.target(trimmedAddress, scheme: original.kind.rawValue),
              raw.isEmpty == trimmedAddress.isEmpty else { return nil }
        // "@" belongs in this list too. Without it `admin@10.0.0.1` typed here
        // was saved whole as the address and could never connect, while the
        // Quick Connect box beside it took the same text apart — the last of
        // the "two doors, different rules" this parser exists to close.
        guard raw.contains(":") || raw.contains("[") || raw.contains("@") || raw.contains("/") else {
            return (raw, nil, nil)
        }
        guard let parsed = ConnectParser.parse(raw, requireHostShape: false, lowestPort: original.kind.lowestPort) else { return nil }
        // ConnectParser fills in 22 when no port was typed.
        return (parsed.address,
                parsed.port == 22 && !ConnectParser.typedPort(raw) ? nil : original.kind.port(typed: parsed.port, in: raw),
                parsed.username.isEmpty ? nil : parsed.username)
    }

    /// The credential picked in the Credential row, when it still exists.
    /// A stale id (the credential was deleted from under this host) resolves
    /// to nil on purpose: the form then shows the manual Username/Password
    /// fields, which is the only thing left that can still name a login.
    private var selectedCredential: Credential? {
        model.credentialStore.credential(for: credentialSelection)
    }

    /// A chosen credential names its own user and its password is fetched by
    /// credential id — so the name has to come from the same place as the
    /// secret. Quick Connect has always done this (`selected.username`); this
    /// form stored the host's existing username instead, which is how a host
    /// called `admin` came to connect as admin with the auditor credential's
    /// password. The rules below only decide the MANUAL case.
    ///
    /// The field wins once the person has touched it AT ALL — first touch,
    /// not last. Touch Username, then paste `audit@switch.test` into Host, and
    /// the typed name still wins. That is deliberate: a paste must not quietly
    /// replace something typed by hand, and `parsedPort` behaves the same way,
    /// so the two fields cannot surprise in opposite directions. (An earlier
    /// note of mine called this "whichever was touched last", which is not what
    /// the code does.)
    ///
    /// Why the rule exists at all: this form is not Quick Connect. There the
    /// Username field starts EMPTY, so "the field wins" costs nothing. Here it
    /// arrives pre-filled with the host's current user, so "the field wins"
    /// meant pasting `audit@switch.test` saved `audit` nowhere at all: the
    /// address half was taken, the user half was dropped, and the host went on
    /// logging in as whoever it used to. A review measured exactly that.
    private var effectiveUsername: String {
        if let credential = selectedCredential, !credential.username.isEmpty {
            return credential.username
        }
        if usernameEdited { return trimmedUsername }
        if let fromAddress = splitAddress?.user { return fromAddress }
        return trimmedUsername
    }

    private var addressError: String? {
        guard hasTCPEndpoint, !trimmedAddress.isEmpty else { return nil }
        if trimmedAddress.contains(where: { $0.isWhitespace }) { return String(localized: "Host must not contain spaces") }
        // Word for word what Quick Connect says. Two forms that accept the same
        // text should also refuse it the same way.
        if trimmedAddress.hasSuffix("@") { return String(localized: "Host is missing after the “@”") }
        guard splitAddress != nil else {
            return trimmedAddress.contains(":") && !trimmedAddress.contains("/")
                ? String(localized: "Port after “:” must be 1-65535") : String(localized: "Host is not a valid address")
        }
        return nil
    }

    private var isValid: Bool {
        if trimmedName.isEmpty || trimmedAddress.isEmpty { return false }
        if hasTCPEndpoint, parsedPort == nil || addressError != nil { return false }
        if original.kind == .ssh, forwardError != nil { return false }
        // Any red line under "Via jump host" — typed text that does not
        // parse, a saved bastion that is gone or loops back — greys Save out.
        if original.kind == .ssh, HostFormPlan.jumpBlocksSave(fieldError: jumpError) { return false }
        // Authentication ▸ Key logs in with a credential's key: none (or one
        // deleted since it was picked) = no Save.
        if original.kind == .ssh,
           HostFormPlan.keyBlocksSave(authMethod, selection: credentialSelection, in: credentialStore.credentials) { return false }
        return true
    }

    private func save() {
        var host = original
        host.name = trimmedName
        // The host half only: a `:port` typed into this field belongs in the
        // Port field, not in the address the SSH layer is handed.
        host.address = splitAddress?.host ?? trimmedAddress
        host.username = effectiveUsername
        // The literal, `.auto` included — same rule as Quick Connect since
        // `HostCompleteness` landed: a family written here is this host's
        // ANSWER, and only `nil` means "nobody ever said". Writing nil for
        // Auto would let the completion path in `Host.completed` hand this
        // host another entry's family the next time it is opened as a target.
        host.vendor = vendor
        host.noLog = noLog ? true : nil
        host.environment = environment
        switch original.kind {
        case .ssh:
            // isValid already guarantees a parsed in-range port; the
            // fallback only satisfies the compiler.
            host.port = parsedPort ?? 22
            // "None (enter manually)" writes nil, and on a SAVED host that nil
            // is an answer — the entry is a complete configuration, not a
            // target. It is honoured only if whoever opens it says
            // `HostCompleteness.complete`; opened as a target it can still be
            // handed the credential of another entry on the same endpoint.
            // See the note on `HostCompleteness` in Models.swift.
            // Only an id that still resolves: one deleted while the sheet was
            // open (here or by Sync) is not written back for Sync to spread.
            host.credentialID = HostFormPlan.liveSelection(credentialSelection, in: model.credentialStore.credentials)
            host.cipherMode = cipherMode
            host.agentForward = agentForward
            host.disablePaging = disablePaging
            // One answer in two fields: a saved reference, or the typed text.
            host.jumpHostID = jumpHostID
            host.jumpSpec = JumpTarget.storedSpec(text: jumpText, jumpHostID: jumpHostID)
            // A valid forward typed but not added with + is saved too.
            host.forwards = PortForwardSpec.stored(forwards, draft: forwardDraft)
            host.authMethod = authMethod == .automatic ? nil : authMethod
            host.isJumpServer = isJumpServer ? true : nil
            host.sshBadge = isJumpServer ? nil : sshBadge
            // `selectedCredential`, not `credentialSelection`: the same
            // question the form asked when it decided to show the password
            // field at all. A host pointing at a deleted credential shows it,
            // and a password typed there has to be saved, not dropped — but
            // only while it is on screen: typed, then hidden by switching to
            // Agent, it is neither saved nor attached (Add's rule too).
            if HostFormPlan.savesTypedPassword(password, method: authMethod, credentialResolves: selectedCredential != nil) {
                // The trimmed username, like the host's: an untrimmed one
                // would be stored in the credential and inherited by every
                // host that later picks it.
                let credential = model.credentialStore.add(
                    name: PasswordsPlan.name(user: effectiveUsername, host: host.address),
                    username: effectiveUsername,
                    password: password
                )
                host.credentialID = credential.id
            }
        case .rdp, .vnc:
            host.vendor = original.vendor
            host.port = parsedPort ?? original.kind.defaultPort
            host.credentialID = HostFormPlan.liveSelection(credentialSelection, in: model.credentialStore.credentials)
            if HostFormPlan.savesTypedPassword(password, method: .automatic, credentialResolves: selectedCredential != nil) {
                host.credentialID = model.credentialStore.add(name: PasswordsPlan.name(user: effectiveUsername, host: host.address),
                                                              username: effectiveUsername, password: password).id
            }
        case .telnet:
            host.port = parsedPort ?? Host.defaultTelnetPort
        case .serial:
            host.port = baud
        case .local, .web, .split, .unsupported:
            break
        }
        // The cached password belongs to the OLD user@address:port.
        if let old = model.store.groups.flatMap(\.hosts).first(where: { $0.id == host.id }) {
            model.forgetCachedPassword(for: old)
        }
        model.store.updateHost(host)
        // Reaches (6.1): a Jump Server's groups; one that stops being a Jump
        // Server reaches nothing any more.
        if original.kind == .ssh, isJumpServer || original.isJumpServer == true {
            model.store.setReaches(isJumpServer ? reaches : [], for: host.id)
        }
        dismiss()
        if isJumpServer, addBehind {
            let id = host.id
            DispatchQueue.main.async { AppModel.shared.openAddHost(via: id) }
        }
    }
}

extension HostEditSheet {
    /// Shown when asked for — and always while one of its fields has an
    /// error, or Save would be greyed out with the reason folded away.
    var advancedShown: Bool {
        showAdvanced || (original.kind == .ssh && (jumpError != nil || forwardError != nil))
    }

    /// The red line under the forwards row (it also blocks Save).
    var forwardError: String? { forwardDraft?.error(adding: forwards) }

    /// What "Disable paging on connect" will actually type, for the family
    /// picked above — or why it types nothing.
    var disablePagingCaption: String {
        if let command = vendor.disablePagingCommand {
            return String(localized: "Sends “\(command)” once the shell is up, so long output is not paged. Shown in the session and the log like anything else typed.")
        }
        switch vendor {
        case .fortios:
            return String(localized: "FortiOS has no per-session switch (its only one is a config change), so nothing is sent — Auto-page in the View menu answers --More-- for you instead.")
        case .auto:
            return String(localized: "Pick a device family above to enable this: Auto does not know which command the device wants. Auto-page in the View menu works regardless.")
        default:
            return String(localized: "Nothing is sent for this family. Auto-page in the View menu answers --More-- for you instead.")
        }
    }
}

extension HostEditSheet {
    /// Saved SSH hosts this one may hop through — every one but itself.
    /// One behind a bastion of its own too (6.1 (34)), unless its route
    /// comes back through this host or is already `JumpTarget.maxHops` long.
    var jumpCandidates: [Host] {
        let saved = model.store.groups.flatMap(\.hosts)
        return saved.filter { JumpTarget.canBeBastion($0, for: original.id, saved: saved, groups: model.store.groups) }
    }

    /// The red line under "Via jump host" (see `JumpTarget.fieldError`).
    var jumpError: String? {
        JumpTarget.fieldError(text: jumpText, jumpHostID: jumpHostID,
                              candidates: jumpCandidates, saved: model.store.groups.flatMap(\.hosts))
    }
}
