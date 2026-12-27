import Foundation
import SwiftUI

/// Form for ad-hoc SSH / Telnet / Serial connections from the + menu.
/// Supports saved credentials (Keychain-backed), a target group picker,
/// and an optional "save session" toggle.
struct QuickConnectSheet: View {
    let kind: ConnectionKind
    /// Add Host… (sidebar ≡): save to a group, connect nothing. SSH only.
    var addOnly = false
    /// Add Host…: the SSH | Web switch (`AddHostSheet`); nil elsewhere.
    var kindSwitch: Binding<ConnectionKind>? = nil
    /// Add Host's Jump type (6.1): an SSH host saved as a Jump Server.
    var jumpSwitch: Binding<Bool>? = nil
    private var isJumpServer: Bool { addOnly && kind == .ssh && (jumpSwitch?.wrappedValue ?? false) }
    /// A group's context menu → Add Host…: the group the form starts in.
    var initialGroup: String? = nil
    /// Recent → Save as Host…: the recent's values (`RecentSave`), filled in once.
    var prefill: Host? = nil
    /// Reaches ▸ New Host… (6.0 (28)): starts with this Jump Server set.
    var initialJumpVia: UUID? = nil
    @State private var prefilled = false
    /// Reaches ▸ New Host… picked: after Add, a new Add Host opens behind it.
    @State private var addBehind = false
    /// Optimization ▸ Environment Tags (6.0 (30)).
    @State private var environment: HostEnvironment?
    /// Add Host's SSH label (6.0 (35)), from the badge menu.
    @Environment(\.sshBadgeSwitch) private var sshBadgeSwitch

    @EnvironmentObject var model: AppModel
    /// Observed explicitly: `credentials` is @Published on CredentialStore,
    /// not on AppModel, so observing `model` alone never redraws this list.
    /// It looked fine only because every interaction happened to touch some
    /// local @State as well.
    @ObservedObject private var credentialStore = AppModel.shared.credentialStore
    @Environment(\.dismiss) private var dismiss

    // Connection
    @State private var name = ""
    @State private var address = ""
    @State private var port = "22"
    /// Whether the user touched the Port field. `parsedPort` lets a `:port`
    /// in the Host field win over the DEFAULT 22, not over a 22 the user
    /// typed back deliberately — the same `portEdited` rule HostEditSheet
    /// has; testing `value == 22` alone could not tell the two apart.
    @State private var portEdited = false
    /// The telnet form swaps the 22 for 23 on appear; that change is not the
    /// user's and must not count as touching the field.
    @State private var settingDefaultPort = false

    // Credential
    @State private var credentialSelection: UUID?   // nil = enter manually
    @State private var username = ""
    @State private var password = ""
    @State private var saveCredential = false
    @State private var autoTickedCredential = false
    @State private var credentialName = ""
    @State private var cipherMode: CipherMode = .auto
    @State private var agentForward = false
    /// Via jump host (SheepJump): a saved SSH host to tunnel through, or
    /// nil for a direct connection. Edit Host has had this since 4.2 (4);
    /// the user missed it here (4.2 (9)).
    @State private var jumpHostID: UUID?
    /// The same row's text: the picked host's `user@address`, or a bastion
    /// typed by hand (`Host.jumpSpec`). See `JumpHostRow`.
    @State private var jumpText = ""
    /// Edit Host → "Disable paging on connect" (SSH only; see `Vendor.disablePagingCommand`).
    @State private var disablePaging = false
    /// Highlight device family. `.auto` leaves passive stream detection ON; a
    /// specific pick is a manual/saved choice, so detection is off for it.
    @State private var vendor: Vendor = .auto

    // Serial
    @State private var device = ""
    @State private var baud = Self.defaultBaud
    @State private var devices: [String] = []

    // Save session — off by default: Recent already remembers ad-hoc
    // connections; saving to a group is an explicit choice.
    @State private var saveSession = false
    @State private var groupSelection = QuickConnectSheet.defaultGroup
    @State private var newGroupName = ""
    /// "Don't log this session" -> `Host.noLog` (SSH and serial alike). Unticked =
    /// follow File > Log Sessions to File.
    @State private var noLog = false
    /// SSH: the Advanced settings are shown (opened for a prefill that has one set).
    @State private var showAdvanced = false
    /// SSH port forwards (see `PortForwardSpec`); `forwardDraft` is the open add form.
    @State private var forwards: [PortForwardSpec] = []
    @State private var forwardDraft: ForwardDraft?
    @State private var authMethod: SSHAuthMethod = .automatic
    /// A Jump Server's Reaches (6.1): groups that connect through it.
    @State private var reaches: Set<UUID> = []

    private static let defaultGroup = "Quick Connect"
    private static let newGroupTag = "\u{0}new-group"
    private static let baudRates = ConsoleBaud.rates
    /// Console ports on network gear are 9600 8N1 out of the box — Cisco,
    /// Aruba, Huawei and Juniper all ship that way. A device that names
    /// itself (an Aruba CX USB-C port, 115200) sets its own when picked.
    private static let defaultBaud = ConsoleBaud.standard

    private var groupNames: [String] {
        var names = model.store.groupChoiceLabels
        if !names.contains(Self.defaultGroup) {
            names.insert(Self.defaultGroup, at: 0)
        }
        return names
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(addOnly ? String(localized: "Add Host")
                 : kind == .ssh ? String(localized: "New SSH Tab")
                 : kind == .telnet ? String(localized: "New Telnet Tab")
                 : kind == .rdp ? String(localized: "New RDP Tab")
                 : kind == .vnc ? String(localized: "New VNC Tab")
                 : String(localized: "New Serial Tab"))
                .font(.headline)
            // The type tabs under the title (6.1 (10)). One hop only (Fable
            // round 6): a host that goes through a jump host is not offered Jump.
            if let kindSwitch { HostKindTabs(kind: kindSwitch, jump: hasOwnJump && !isJumpServer ? nil : jumpSwitch) }

            Form {
                if isTCP {
                    TextField("Host / IP", text: $address, prompt: Text("10.10.1.1"))
                        .formRow("Host / IP")
                    if let addressError {
                        Text(addressError)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.destructive)
                    }
                }
                if isTCP || addOnly {
                    // The address first, so a hurried connection is type + Return
                    // (6.2 (15), the owner; was Name first). The badge stays with the name.
                    HStack(spacing: 8) {
                        if kindSwitch != nil { HostKindSwitch(kind: kind, jump: isJumpServer) }
                        TextField("Name", text: $name, prompt: Text("optional"))
                    }
                    .formRow("Name")
                }
                if isTCP {
                    TextField("Port", text: $port, prompt: Text(verbatim: String(kind.defaultPort)))
                        .formRow("Port")
                        .onChange(of: port) {
                            if settingDefaultPort { settingDefaultPort = false } else { portEdited = true }
                        }
                    if let portError {
                        Text(portError)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.destructive)
                    }
                }
                if hasLogin {
                    if kind == .ssh { AuthMethodRow(method: $authMethod)
                        .onChange(of: authMethod) { _, method in
                            // A credential the new method cannot use is dropped.
                            if method == .agent { credentialSelection = nil }
                            if method == .key, let id = credentialSelection,
                               model.credentialStore.credential(for: id)?.publicKey == nil { credentialSelection = nil }
                            if method == .key, credentialSelection == nil { credentialSelection = keyCredentials.first?.id }
                        } }
                    if authMethod != .agent {
                        FormPopup(selection: $credentialSelection,
                                  items: (authMethod == .key ? [] : [.option(String(localized: "Enter manually"), nil)])
                                      + AuthMethodRow.credentials(model.credentialStore.credentials, for: authMethod).map {
                                      .option($0.menuLabel, $0.id)
                                  })
                        .formRow("Credential")
                        if authMethod == .key, keyCredentials.isEmpty {
                            Text("No credential has a key yet — Hosts ▸ Credentials…")
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.destructive)
                        }
                    }

                    if credentialSelection == nil, authMethod != .key {
                        TextField("Username", text: $username, prompt: Text(verbatim: kind == .vnc ? "" : "admin"))
                            .formRow("Username")
                        if authMethod != .agent {
                            RevealableSecureField(title: "Password", text: $password)
                                .formRow("Password")
                            // Named user@host by itself; renamed in Credentials (the
                            // user, 6.0 (28): a name field here only confused).
                            Toggle("Save as credential", isOn: $saveCredential)
                        }
                    }

                    if isJumpServer {
                        ReachesRow(reaches: $reaches, groups: model.store.groups, addBehind: $addBehind)
                    } else if kind == .ssh, familiesOn {
                        FormPopup(selection: $vendor, items: Vendor.allCases.map { .option($0.localizedLabel, $0) })
                            .formRow("Device family")
                    }
                } else if kind == .telnet, familiesOn {
                    FormPopup(selection: $vendor, items: Vendor.allCases.map { .option($0.localizedLabel, $0) })
                        .formRow("Device family")
                }
                if !isTCP {
                    HStack {
                        Picker("Device", selection: $device) {
                            if devices.isEmpty {
                                Text("No serial device found").tag("")
                            }
                            ForEach(devices, id: \.self) { path in
                                Text((path as NSString).lastPathComponent).tag(path)
                            }
                        }
                        Button {
                            devices = Self.serialDevices()
                            if !devices.contains(device) {
                                device = devices.first ?? ""
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13))
                                .frame(width: 30, height: 26)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Rescan serial devices (plug the console cable into a powered switch first)")
                    }
                    FormPopup(selection: $baud, items: Self.baudRates.map { .option(String($0), $0) })
                        .formRow("Baud rate")
                        // Picking a device sets the speed it wants (5.0 (39));
                        // the popup still overrides it.
                        .onChange(of: device) { _, path in
                            baud = ConsoleBaud.baud(for: SerialWatcher.usbDevice(at: path))
                        }
                    if familiesOn {
                        FormPopup(selection: $vendor, items: Vendor.allCases.map { .option($0.localizedLabel, $0) })
                            .formRow("Device family")
                    }
                }

                if OptimizationPlan.Feature.isOn(.environmentTags) {
                    EnvironmentRow(environment: $environment)
                }
                Divider()

                if isTCP || addOnly {
                    if !addOnly {
                        Toggle("Save to Group", isOn: $saveSession)
                            .help("Also keep this connection as a host in a group.")
                    }
                    if saveSession || addOnly {
                        FormPopup(selection: $groupSelection,
                                  items: groupNames.map { .option($0, $0) } + [.separator, .option(String(localized: "New group…"), Self.newGroupTag)])
                            .formRow("Group")
                        if groupSelection == Self.newGroupTag {
                            TextField("Group name", text: $newGroupName, prompt: Text("Branch — BKK"))
                                .formRow("Group name")
                        }
                    }
                }
                if !kind.isRemoteDesktop { noLogToggle }
                if kind == .ssh {
                    // Only when the family HAS a pager-off command (5.0 (59),
                    // the user: a greyed row under Auto only added clutter).
                    if vendor.disablePagingCommand != nil, !isJumpServer {
                        Toggle("No Paging", isOn: $disablePaging)
                            .help("Turns the device's pager off after login (\(vendor.disablePagingCommand ?? "")), so long output is not cut into pages.")
                    }
                    // The connection plumbing most connections never change,
                    // behind Advanced (the user, 2026-10-25: too busy).
                    // Features ▸ Port Forwards in Add Host: the row out in the form.
                    if forwardsOutside {
                        PortForwardsRow(forwards: $forwards, draft: $forwardDraft)
                    }
                    AdvancedToggle(isOn: $showAdvanced)
                    if showAdvanced || jumpError != nil || (forwardError != nil && !forwardsOutside) {
                        FormPopup(selection: $cipherMode, items: CipherMode.allCases.map { .option($0.label, $0) })
                            .formRow("Cipher mode")
                        Toggle("Forward SSH agent", isOn: $agentForward)
                        // 6.1: a jump path is set on the Jump Server (Reaches)
                        // or a group; a host's own one shows only to be changed.
                        // Not on a Jump Server: it never goes through one (Fable round 7).
                        if hasOwnJump, !isJumpServer {
                            JumpHostRow(text: $jumpText, jumpHostID: $jumpHostID,
                                        candidates: jumpCandidates,
                                        render: { JumpHostRow.text(for: $0, credentials: credentialStore) })
                        }
                        if let jumpError {
                            Text(jumpError)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.destructive)
                        }
                        if !forwardsOutside {
                            PortForwardsRow(forwards: $forwards, draft: $forwardDraft)
                        }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(addOnly ? "Add" : "Connect") { connect() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: SheetLayout.width)
        .sheepSheetChrome()
        .noAutoFill()
        // A credential deleted while the sheet is open goes back to "Enter
        // manually" (Edit Host and GroupCredentialSheet do the same).
        .onChange(of: credentialStore.credentials) { _, credentials in
            credentialSelection = HostFormPlan.liveSelection(credentialSelection, in: credentials)
        }
        // Add Host opens nothing, so a typed password has no session to go
        // to: it is kept as a credential (shown ticked), never dropped.
        .onChange(of: password) {
            // Ticked ONCE, when a password first appears — after that the
            // toggle is the user's: unticking it means "don't keep it".
            if addOnly, !autoTickedCredential, credentialSelection == nil, !password.isEmpty {
                autoTickedCredential = true
                saveCredential = true
            }
        }
        .onAppear {
            // Features ▸ Key-based SSH first: a new SSH host starts on Key
            // when a credential has one.
            if kind == .ssh, prefill == nil, authMethod == .automatic,
               OptimizationPlan.Feature.isOn(.keyFirst), !keyCredentials.isEmpty {
                authMethod = .key
            }
            if let via = initialJumpVia, jumpHostID == nil,
               let bastion = model.store.groups.flatMap(\.hosts).first(where: { $0.id == via }) {
                jumpHostID = via
                jumpText = JumpHostRow.text(for: bastion, credentials: credentialStore)
                showAdvanced = true
            }
            if let initialGroup, groupNames.contains(initialGroup) { groupSelection = initialGroup }
            if kind.isRemoteDesktop, let prefill, prefill.kind == kind, !prefilled {
                prefilled = true
                name = prefill.name
                address = prefill.address
                port = String(prefill.port)
                portEdited = true
                username = prefill.username
                credentialSelection = HostFormPlan.liveSelection(prefill.credentialID, in: model.credentialStore.credentials)
                environment = prefill.environment
            }
            if kind == .telnet, let prefill, prefill.kind == .telnet, !prefilled {
                // Recent → Save as Host… on a telnet recent.
                prefilled = true
                name = prefill.name
                address = prefill.address
                port = String(prefill.port)
                portEdited = true
                noLog = prefill.skipsLog
                vendor = prefill.highlightVendor
                environment = prefill.environment
            }
            if kind == .ssh, let prefill, !prefilled {
                prefilled = true
                name = prefill.name
                address = prefill.address
                port = String(prefill.port)
                portEdited = true
                username = prefill.username
                credentialSelection = HostFormPlan.liveSelection(prefill.credentialID, in: model.credentialStore.credentials)
                cipherMode = prefill.cipherMode ?? .auto
                agentForward = prefill.agentForward ?? false
                disablePaging = prefill.disablePaging ?? false
                noLog = prefill.skipsLog
                vendor = prefill.highlightVendor
                showAdvanced = prefill.hasAdvancedSettings
                forwards = prefill.forwardSpecs
                authMethod = prefill.authMethod ?? .automatic
                environment = prefill.environment
                jumpHostID = prefill.jumpHostID
                if let jumpID = prefill.jumpHostID {
                    jumpText = model.store.groups.flatMap(\.hosts).first { $0.id == jumpID }
                        .map { JumpHostRow.text(for: $0, credentials: credentialStore) } ?? ""
                } else {
                    jumpText = prefill.jumpSpecValue ?? ""
                }
            }
            if kind == .telnet || kind.isRemoteDesktop {
                if !portEdited, port != String(kind.defaultPort) {
                    settingDefaultPort = true
                    port = String(kind.defaultPort)
                }
                if kind == .telnet { return }
            }
            guard hasLogin else {
                // The serial form has no text field at all, so there is
                // nothing here to force a layout for — taking the user's
                // input source away would be pure loss.
                devices = Self.serialDevices()
                device = devices.first ?? ""
                return
            }
            // Switch to an English layout before any secure field grabs
            // focus — macOS blocks input-source switching during secure input.
            AuthPrompt.forceASCIIKeyboard()
        }
    }

    private var keyCredentials: [Credential] {
        AuthMethodRow.credentials(model.credentialStore.credentials, for: .key)
    }

    /// A per-host jump path from before 6.1 (a recent, a prefill).
    /// Settings ▸ Optimization ▸ Features (6.0 (29)).
    private var familiesOn: Bool { OptimizationPlan.Feature.isOn(.deviceFamilies) }
    private var forwardsOutside: Bool { OptimizationPlan.Feature.isOn(.forwardsInAddHost) }

    private var hasOwnJump: Bool { jumpHostID != nil || !jumpText.isEmpty }

    private var noLogToggle: some View {
        Toggle("Don't Log", isOn: $noLog)
            .help("This session never writes a log file, even with Log Sessions to File on. Saved with the host if you save it.")
    }

    /// SSH and telnet: a host and a TCP port. Telnet has no login of its
    /// own — the device asks for one in the stream.
    private var isTCP: Bool { kind == .ssh || kind == .telnet || kind.isRemoteDesktop }
    /// SSH, RDP and VNC log in with a user and a password of ours.
    private var hasLogin: Bool { kind == .ssh || kind.isRemoteDesktop }

    private var defaultCredentialName: String { PasswordsPlan.name(user: effectiveUsername, host: targetHost) }

    /// Address with surrounding whitespace/newlines stripped — pasted
    /// values often carry a trailing newline.
    private var trimmedAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Same reason as the address: a username pasted out of a runbook keeps
    /// its trailing space, and " admin" fails authentication while looking
    /// exactly like "admin" in the field — and it would be saved that way
    /// into the credential too.
    private var trimmedUsername: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The Username field wins; the `user@` half of the Host field is the
    /// fallback, so typing the whole target in one place does what it looks
    /// like it does.
    private var effectiveUsername: String {
        trimmedUsername.isEmpty ? (splitTarget?.user ?? "") : trimmedUsername
    }

    /// The Host field takes a whole target, not just a hostname: the sidebar's
    /// connect box has always accepted `user@host:port` and `[2001:db8::1]`,
    /// people type the same thing here out of habit, and a form that refuses
    /// what the box beside it accepts is just two doors with different rules.
    ///
    /// `ConnectParser` IS that rule — one parser, so the two entry points
    /// cannot drift. It splits at the last "@" (ssh's rule, so a UPN username
    /// survives), takes `:port` off the end, unwraps a bracketed IPv6 address
    /// and refuses whitespace anywhere. A plain hostname parses as itself.
    /// nil means "this text is not a target". The distinction matters: the
    /// first version of this fell back to the raw string whenever the parser
    /// said no, so `10.0.0.1:abc`, `h:99999` and a bare trailing colon all
    /// sailed through validation and were handed to the SSH layer AS A HOSTNAME —
    /// producing a DNS error that says nothing about the port. The comment on
    /// `addressError` claimed those were caught; they were not.
    private var splitTarget: (user: String?, host: String, port: Int?)? {
        // A link of this kind (`ssh://admin@10.0.0.1:2222`) is the host in it.
        guard let raw = ConnectParser.target(trimmedAddress, scheme: kind.rawValue),
              raw.isEmpty == trimmedAddress.isEmpty else { return nil }
        guard raw.contains("@") || raw.contains(":") || raw.contains("[") || raw.contains("/") else {
            return (nil, raw, nil)   // an ordinary hostname: nothing to take apart
        }
        // requireHostShape: false — in a Host field, `switch1:2222` is a host
        // and a port, not a search term.
        guard let parsed = ConnectParser.parse(raw, requireHostShape: false, lowestPort: kind.lowestPort) else { return nil }
        return (parsed.username.isEmpty ? nil : parsed.username,
                parsed.address,
                parsed.port == 22 && !ConnectParser.typedPort(raw) ? nil : kind.port(typed: parsed.port, in: raw))
    }

    /// What actually goes to the SSH layer.
    /// The host half. When the target does not parse there is no host half
    /// — the raw text stands in so the field is not blanked while the user is
    /// still typing, and `addressError` is what refuses it.
    private var targetHost: String { splitTarget?.host ?? trimmedAddress }

    /// ConnectParser refuses whitespace ANYWHERE in a target and this form has
    /// to as well — trimming alone accepts "10.0.0.1 #core" (copied with its
    /// comment) and hands it over raw, where it comes back as a DNS error
    /// nobody can read. The check is on the HOST half, so the shorthand above
    /// still works.
    private var addressError: String? {
        guard isTCP, !trimmedAddress.isEmpty else { return nil }
        // Kept ahead of the parser's own verdict: `admin@` is a specific
        // mistake with a specific answer, and letting it fall through to the
        // general "not a valid address" made the message worse than it was.
        if trimmedAddress.hasSuffix("@") { return String(localized: "Host is missing after the “@”") }
        if targetHost.isEmpty { return String(localized: "Host is missing after the “@”") }
        if targetHost.contains(where: { $0.isWhitespace }) { return String(localized: "Host must not contain spaces") }
        // Everything ConnectParser refuses, refused here with a name. The test
        // is the parser itself, not a list of characters copied out of it —
        // that list was missing ":" and let a malformed port through.
        guard splitTarget != nil else {
            return trimmedAddress.contains(":") && !trimmedAddress.contains("/")
                ? String(localized: "Port after “:” must be 1-65535") : String(localized: "Host is not a valid address")
        }
        if targetHost.contains("@") || targetHost.contains("[") || targetHost.contains("]") {
            return String(localized: "Host is not a valid address")
        }
        return nil
    }

    /// the SSH connect needs a TCP port — reject values it can't
    /// represent instead of trapping at connect time.
    ///
    /// A port typed into the Host field (`10.0.0.1:2222`) wins over the Port
    /// field's default: pasting a full target and then being connected to 22
    /// is the kind of surprise that costs a session. An explicitly changed Port
    /// field still wins over that.
    private var parsedPort: Int? {
        let trimmed = port.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty Port field with a port in the Host field is not an error:
        // `10.0.0.1:2222` carries everything needed, and Connect used to sit
        // there disabled saying "Port must be 1-65535" while the port the user
        // had typed was on screen in the field beside it.
        guard let value = Int(trimmed), (1...65535).contains(value) else {
            return trimmed.isEmpty ? splitTarget?.port : nil
        }
        if let fromTarget = splitTarget?.port, !portEdited { return fromTarget }
        return value
    }

    private var portError: String? {
        guard isTCP, parsedPort == nil else { return nil }
        return String(localized: "Port must be 1-65535")
    }

    private var isValid: Bool {
        switch kind {
        case .ssh:
            return parsedPort != nil && !targetHost.isEmpty && addressError == nil
                && !HostFormPlan.jumpBlocksSave(fieldError: jumpError) && forwardError == nil
                && !HostFormPlan.keyBlocksSave(authMethod, selection: credentialSelection, in: credentialStore.credentials)
        case .telnet, .rdp, .vnc:
            return parsedPort != nil && !targetHost.isEmpty && addressError == nil
        default: return !device.isEmpty
        }
    }

    /// The red line under the forwards row (it also blocks Connect).
    private var forwardError: String? {
        kind == .ssh ? forwardDraft?.error(adding: forwards) : nil
    }

    /// Saved SSH hosts that can be a bastion (`JumpTarget.canBeBastion`, the
    /// same rule as Edit Host): one behind a bastion of its own too, while
    /// the route has room for one more hop.
    private var jumpCandidates: [Host] {
        let saved = model.store.groups.flatMap(\.hosts)
        return saved.filter { JumpTarget.canBeBastion($0, for: nil, saved: saved, groups: model.store.groups) }
    }

    /// The red line under "Via jump host" (see `JumpTarget.fieldError`).
    private var jumpError: String? {
        guard kind == .ssh, !isJumpServer else { return nil }
        return JumpTarget.fieldError(text: jumpText, jumpHostID: jumpHostID,
                                     candidates: jumpCandidates, saved: model.store.groups.flatMap(\.hosts))
    }

    private var targetGroup: String? {
        guard isTCP || addOnly, saveSession || addOnly else { return nil }
        if groupSelection == Self.newGroupTag {
            // The store's group-name pass, not just a trim: a pasted U+2028
            // survived `trimmingCharacters` and made a raw group, and a
            // relaunch then turned the same text into a SECOND group. One
            // decision, shared with `AppModel.saveSession` (blank falls back to
            // "Quick Connect", as before).
            return HostStore.quickConnectGroupName(newGroupName)
        }
        return groupSelection
    }

    /// Builds the host this form describes and opens it.
    ///
    /// Everything below is a `HostCompleteness.complete` host: every field on
    /// it is an answer, and the empty ones are answers too — "Enter manually"
    /// with no password means ASK ME, not "quietly use the credential saved
    /// against this address", and "Auto" means detect, even when a saved host
    /// on the same endpoint names a family. `AppModel.connectQuick` is the
    /// only consumer and opens with `.complete` for exactly that reason; if a
    /// second caller ever appears it has to say the same thing, or this form's
    /// two most visible choices go back to being silently overruled by
    /// hosts.json.
    private func connect() {
        var host: Host
        // The store's pass (see `ConfigurationHygiene.cleanedName`), not just
        // a trim: a pasted soft line break in the session name otherwise
        // reaches the sidebar row and the tab title intact.
        let trimmedName = ConfigurationHygiene.cleanedName(name)
        if hasLogin {
            var hostUsername = effectiveUsername
            // Only an id that still resolves (the same rule as Edit Host).
            var credentialID = HostFormPlan.liveSelection(credentialSelection, in: model.credentialStore.credentials)

            if let selected = model.credentialStore.credential(for: credentialSelection) {
                hostUsername = selected.username
            } else if saveCredential, !addOnly, HostFormPlan.savesTypedPassword(password, method: authMethod, credentialResolves: false) {
                // CredentialStore skips the Keychain write for an empty
                // password, which left the host bound to a credential that
                // could never authenticate and prompted on every connect.
                let typedName = credentialName.trimmingCharacters(in: .whitespacesAndNewlines)
                let credential = model.credentialStore.add(
                    name: typedName.isEmpty ? defaultCredentialName : typedName,
                    username: effectiveUsername,
                    password: password
                )
                credentialID = credential.id
            }

            host = Host(
                // A name of nothing but spaces is not a name — it would be
                // the tab title and the sidebar row.
                name: trimmedName.isEmpty ? targetHost : trimmedName,
                kind: kind,
                address: targetHost,
                // isValid already guarantees a parsed in-range port; the
                // fallback only satisfies the compiler.
                port: parsedPort ?? kind.defaultPort,
                username: hostUsername,
                credentialID: credentialID,
                cipherMode: kind == .ssh ? cipherMode : nil,
                agentForward: kind == .ssh ? agentForward : nil
            )
        } else if kind == .telnet {
            host = Host(
                name: trimmedName.isEmpty ? targetHost : trimmedName,
                kind: .telnet,
                address: targetHost,
                port: parsedPort ?? Host.defaultTelnetPort
            )
        } else {
            host = Host(
                name: trimmedName.isEmpty ? (device as NSString).lastPathComponent : trimmedName,
                kind: .serial,
                address: device,
                port: baud
            )
        }
        // The picked value, `.auto` included — this form ANSWERED the
        // question, and `nil` is how a host says nobody asked it. `open`
        // already reads a literal `.auto` the way it reads nil for the
        // detection switch (`if let v = host.vendor, v != .auto`), so
        // detection still runs; what changes is that the answer survives
        // being written to a group or a recent, where nil would later be
        // read as a hole and filled from whatever saved host shares this
        // endpoint. HostEditSheet has always stored the literal — the two
        // doors now say the same thing.
        host.vendor = kind.isRemoteDesktop ? nil : vendor
        host.noLog = noLog ? true : nil
        host.environment = environment
        if kind == .ssh, !isJumpServer { host.sshBadge = sshBadgeSwitch?.wrappedValue }
        if kind == .ssh {
            host.disablePaging = disablePaging
            // Travels with the host into the session, a recent and a saved group.
            // A Jump Server never goes through another one (one hop only).
            host.jumpHostID = isJumpServer ? nil : jumpHostID
            host.jumpSpec = isJumpServer ? nil : JumpTarget.storedSpec(text: jumpText, jumpHostID: jumpHostID)
            host.forwards = PortForwardSpec.stored(forwards, draft: forwardDraft)
            host.authMethod = authMethod == .automatic ? nil : authMethod
            if isJumpServer {
                host.isJumpServer = true
                host.vendor = nil
                host.disablePaging = nil
            }
        }
        // A password typed beside "Enter manually" is for THIS session (it is
        // saved only if "Save as credential" was ticked, and then the host
        // carries the id instead). Empty is not a hole to fill from the
        // Keychain: with `.complete` the nil credential stands, so SSHWorker
        // prompts — which is what "Enter manually" says on the label.
        let sessionPassword: String?
        if hasLogin, credentialSelection == nil, !password.isEmpty, authMethod.allowsPassword {
            sessionPassword = password
        } else {
            sessionPassword = nil
        }
        if addOnly, let targetGroup {
            // Nothing is opened, so a password typed beside "Enter manually"
            // has nowhere to go but a credential — made by `addHost` only
            // once it knows the host is really added or updated (Keep Saved
            // Host must not leave a credential nothing uses).
            var newCredential: AppModel.NewCredential?
            if hasLogin, saveCredential,
               HostFormPlan.savesTypedPassword(password, method: authMethod,
                                               credentialResolves: model.credentialStore.credential(for: credentialSelection) != nil) {
                let typedName = credentialName.trimmingCharacters(in: .whitespacesAndNewlines)
                newCredential = .init(name: typedName.isEmpty ? defaultCredentialName : typedName,
                                      username: effectiveUsername, password: password)
            }
            // Reaches and "add a host behind" once the entry really is saved —
            // after the Update / Keep answer, never on Keep (Fable round 3: a
            // second main.async ran while that alert was still up).
            let wanted = reaches, behind = addBehind, jumping = isJumpServer
            model.addHost(host, toGroupNamed: targetGroup, newCredential: newCredential,
                          formSetsBadge: sshBadgeSwitch != nil,
                          formSetsEnvironment: OptimizationPlan.Feature.isOn(.environmentTags)) { saved in
                guard jumping, saved.isJumpServer == true else { return }
                if !wanted.isEmpty { model.store.setReaches(wanted, for: saved.id) }
                if behind { DispatchQueue.main.async { model.openAddHost(via: saved.id) } }
            }
            dismiss()
            return
        }
        // The sheet goes FIRST (as Open File does): the new tab's card may
        // take the keyboard at once, and a dismiss after that left this sheet up over it
        // (the user, 6.0 (2)).
        dismiss()
        model.connectQuick(
            host: host,
            saveTo: targetGroup,
            password: sessionPassword,
            serialLog: nil
        )
    }

    private static func serialDevices() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
            .filter { $0.hasPrefix("cu.") && $0 != "cu.Bluetooth-Incoming-Port" }
            .map { "/dev/" + $0 }
            .sorted()
    }
}
