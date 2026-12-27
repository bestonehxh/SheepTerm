import Combine
import SwiftUI
import SheepVTRender

/// Handles opened .sheepterm files at the APPLICATION level.
///
/// SwiftUI's `.onOpenURL` inside a WindowGroup made macOS treat the file as
/// a document and open a second window for it — and SheepTerm is
/// single-window on purpose (two windows share AppModel.shared and the same
/// TerminalView instances, so terminals blank and reparent between them).
/// An app delegate that implements `application(_:open:)` consumes the
/// event before that happens.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        // Hop to the next runloop turn before doing anything: the import
        // asks for confirmation with NSAlert.runModal(), and a modal started
        // INSIDE this Apple Event callback does not run at all when the app
        // is already up — runModal returns the default button immediately,
        // so the file was imported with no dialog ever shown. Nothing may be
        // imported without an explicit accept (spec 0.4).
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NSApp?.activate(ignoringOtherApps: true)
                for url in urls {
                    // sheepterm://share#v1.… = a share link; anything else is a .sheepterm file.
                    if url.scheme?.lowercased() == "sheepterm" {
                        ShareLinks.shared.handle(url: url)
                    } else if ["telnet", "ssh"].contains(url.scheme?.lowercased() ?? "") {
                        // A console link from GNS3 / EVE-NG / a browser: a tab,
                        // nothing typed (see ConnectParser.externalLink).
                        if let host = ConnectParser.externalLink(url.absoluteString) {
                            AppModel.shared.open(host: host)
                        }
                    } else {
                        AppModel.shared.importFile(at: url)
                    }
                }
            }
        }
    }

    /// Clicking the Dock icon with the window closed reopens it rather than
    /// creating a second one.
    /// The in-app updater (SheepTermUpdate.swift): first automatic check a
    /// few seconds after launch, then daily while the app stays open.
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Pre-5.0 (14) per-credential Keychain items → the one-item vault,
        // before Sync reads anything (PasswordVault.swift). A no-op once moved.
        PasswordVault.shared.migrate(AppModel.shared.credentialStore.credentials.map(\.id.uuidString)
                                     + ["sheepsync.session"])   // SyncEngine.sessionAccount
        AppUpdater.shared.start()
        SheepTermSync.shared.start()
        ShareLinks.shared.startExpiryWatch()
        // What's New, once per release that has one (WhatsNewPlan). Not in a
        // scripted debug run (screenshots / hooks), unless it is the subject.
        var scripted = false
        #if DEBUG
        let debugEnv = ProcessInfo.processInfo.environment
        scripted = debugEnv.keys.contains { $0.hasPrefix("SHEEPTERM_DEBUG_") } && debugEnv["SHEEPTERM_DEBUG_SHEET"] != "whatsnew"
        #endif
        // Before anything can change a switch: what this Mac had set before
        // 6.1 is kept as a preset of its own, once (the user, 6.1 (2)).
        // Read NOW, decided after Sync's first pull (signed in), so another
        // Mac's "My Settings" is here first and not overwritten (Fable rounds 13, 14).
        if !scripted, let setup = AppModel.shared.setupBeforeUpdate() {
            SheepTermSync.shared.afterFirstSync { AppModel.shared.keepSetupBeforeUpdate(setup) }
        }
        let marketing = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        // 6.1 (64): only what this upgrade brought — read the record this
        // Mac's last launch left, then write this release over it (never lower).
        let defaults = UserDefaults.standard
        let running = WhatsNewPlan.running(marketing: marketing, build: build)
        let news = WhatsNewPlan.selection(lastRun: defaults.string(forKey: WhatsNewPlan.lastRunKey),
                                          seen: defaults.string(forKey: WhatsNewPlan.seenKey),
                                          running: running, usedBefore: AppModel.shared.usedBeforeAtLaunch)
        if !scripted {
            defaults.set(WhatsNewPlan.lastRunAfterLaunch(defaults.string(forKey: WhatsNewPlan.lastRunKey), running: running),
                         forKey: WhatsNewPlan.lastRunKey)
        }
        if !scripted, !news.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { AppModel.shared.openWhatsNew(news) }
        } else if !scripted, OptimizationPlan.needsHomeFirstAsk(.standard) {
            // An updater without What's New this time: the Home question now
            // (with What's New it comes as that closes).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { AppModel.shared.askHomeFirstIfDue() }
        } else if !scripted, !UserDefaults.standard.bool(forKey: AddingHostsSheet.shownKey),
                  AppModel.shared.store.groups.allSatisfy({ $0.hosts.isEmpty }) {
            // 6.1: a Mac with no saved host is shown the ways to add one —
            // once, and never on top of What's New.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { AppModel.shared.showAddingHosts = true }
        }
#if DEBUG
        // Memory-keychain scratch runs: every credential gets a demo password so the screens have something to share.
        if PasswordVault.usesMemoryKeychain {
            for credential in AppModel.shared.credentialStore.credentials where Keychain.passwordWithoutPrompt(for: credential.id) == nil {
                _ = Keychain.setPasswordWithoutPrompt("demo-password-\(credential.name)", for: credential.id)
            }
        }
        // Debug builds only: SHEEPTERM_DEBUG_SHARE_GROUP=<group name> opens that group's Share Link sheet at launch (screenshots, scripted live check).
        let env = ProcessInfo.processInfo.environment
        if let link = env["SHEEPTERM_DEBUG_IMPORT_LINK"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.closeCurrentWorkspace()
                AppModel.shared.showImportLink(link)
            }
        }
        // SHEEPTERM_DEBUG_PING="10.0.0.1, core.lab" types `ping …` in the connect box;
        // SHEEPTERM_DEBUG_PING_LOG=1 opens the tab's log (live check, screenshots).
        // SHEEPTERM_DEBUG_PING_PROMO=<file>: the local tab cats that file
        // (sample device output) and a demo Ping tab opens beside it.
        if let file = env["SHEEPTERM_DEBUG_PING_PROMO"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if let tab = AppModel.shared.selectedTab {
                    // Typed and run (a trailing newline = Return as its own CR).
                    _ = AppModel.shared.terminalHost(ofSession: tab.id)?.sendCommand("clear; PS1='core-sw1# '; cat '\(file)'\n")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.debugPingDemoBeside() }
            }
        }
        // SHEEPTERM_DEBUG_CARD_GALLERY=<path>: every connection-card page, sample data.
        if let path = env["SHEEPTERM_DEBUG_CARD_GALLERY"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { ConnectionCardGallery.show(writingTo: path) }
        }
        // SHEEPTERM_DEBUG_PING_PNG=<path>: a demo Ping tab drawn off screen.
        if let path = env["SHEEPTERM_DEBUG_PING_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let ping = PingTabController()
                ping.loadDemo()
                if let first = ping.rows.first { ping.selection = [first.id] }
                let host = ping.hosting
                host.appearance = Theme.renderAppearance
                // SHEEPTERM_DEBUG_PING_PNG_WIDTH: a narrower pane (a split).
                let width = env["SHEEPTERM_DEBUG_PING_PNG_WIDTH"].flatMap(Double.init) ?? 1100
                host.frame = NSRect(x: 0, y: 0, width: width, height: 640)
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: width, height: 640),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                    ping.close()
                }
            }
        }
        if env["SHEEPTERM_DEBUG_PING_DEMO"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.openPing(inNewTab: true)
                if case .ping(let ping)? = AppModel.shared.selectedTab?.content {
                    ping.loadDemo()
                    if ping.rows.count > 1 { ping.selection = [ping.rows[1].id] }
                }
            }
        }
        if let targets = env["SHEEPTERM_DEBUG_PING"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let host = ConnectParser.parseConnectBox("ping " + targets) else { return }
                AppModel.shared.open(host: host)
                if env["SHEEPTERM_DEBUG_PING_LOG"] == "1", case .ping(let ping)? = AppModel.shared.selectedTab?.content {
                    ping.showLog = true
                }
            }
        }
        // SHEEPTERM_DEBUG_VIEW_MENU=<seconds>: the View menu pops up over the
        // window for 6 s, then its Sidebar ▸ submenu for 6 s (window captures
        // of the regrouped menu; NSLog marks each so a script can time them).
        if let after = env["SHEEPTERM_DEBUG_VIEW_MENU"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                guard let view = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { menu in
                          menu.items.contains { $0.keyEquivalent == "0" && $0.keyEquivalentModifierMask == .command } }),
                      let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 }),
                      let content = window.contentView else { NSLog("debug view menu: not found"); return }
                @MainActor func show(_ menu: NSMenu, _ name: String, at point: NSPoint) {
                    let timer = Timer(timeInterval: 6, target: menu, selector: #selector(NSMenu.cancelTracking), userInfo: nil, repeats: false)
                    RunLoop.main.add(timer, forMode: .common)
                    NSLog("debug view menu: %@ up", name)
                    menu.popUp(positioning: nil, at: point, in: content)
                    NSLog("debug view menu: %@ down", name)
                }
                let top = NSPoint(x: 260, y: content.isFlipped ? 60 : content.bounds.height - 60)
                show(view, "View", at: top)
                if let sidebar = view.items.first(where: { $0.submenu?.items.contains { $0.keyEquivalent == "" && $0.title.contains("Group") } == true })?.submenu {
                    show(sidebar, "Sidebar", at: top)
                }
                // The menu as AppKit holds it, shortcuts included (the submenus' own key equivalents).
                @MainActor func dump(_ menu: NSMenu, _ depth: Int) {
                    menu.update()
                    for item in menu.items where !item.isSeparatorItem {
                        let mods = item.keyEquivalentModifierMask
                        let key = item.keyEquivalent.isEmpty ? "" : (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "")
                            + (mods.contains(.shift) ? "⇧" : "") + (mods.contains(.command) ? "⌘" : "") + item.keyEquivalent
                        NSLog("debug view menu: %@%@ %@%@", String(repeating: "  ", count: depth), item.title, key, item.isEnabled ? "" : " (off)")
                        if let sub = item.submenu, depth < 2 { dump(sub, depth + 1) }
                    }
                }
                dump(view, 0)
            }
        }
        if env["SHEEPTERM_DEBUG_NETWORK_INFO"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.closeCurrentWorkspace()
                AppModel.shared.showNetworkInfo = true
            }
        }
        if env["SHEEPTERM_DEBUG_SHARED_LINKS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.closeCurrentWorkspace()
                AppModel.shared.showSharedLinks = true
            }
        }
        // SHEEPTERM_DEBUG_SHEET=addhost-ssh|addhost-web|addhost-telnet opens Add Host on that kind (addhost-newssh|addhost-newtelnet: the connect form)
        // (edithost:<uuid> is SidebarView's); SHEEPTERM_DEBUG_OPEN_URLS="u1 u2" opens
        // each like ⌘K would; SHEEPTERM_DEBUG_SIDEBAR=1 shows the sidebar. Scratch runs only.
        if env["SHEEPTERM_DEBUG_SIDEBAR"] == "1" || (env["SHEEPTERM_DEBUG_SHEET"] ?? "").hasPrefix("edithost:") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { AppModel.shared.sidebarShown = true }
        }
        // SHEEPTERM_DEBUG_TOGGLE_SIDEBAR=n: the sidebar toggled every n seconds (frame captures of the toggle).
        if let every = env["SHEEPTERM_DEBUG_TOGGLE_SIDEBAR"].flatMap(Double.init), every > 0 {
            Timer.scheduledTimer(withTimeInterval: every, repeats: true) { _ in
                MainActor.assumeIsolated { AppModel.shared.toggleSidebar() }
            }
        }
        // SHEEPTERM_DEBUG_SPLIT=right|down (or several, "right down right"): split the
        // focused pane 3 s in, then once a second (pane margin shots, nested splits).
        // focus-left / focus-up / focus-right / focus-down move the keyboard first
        // (grid shots: a 3 × 3 needs every column split).
        if let split = env["SHEEPTERM_DEBUG_SPLIT"] {
            for (i, word) in split.split(separator: " ").enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + Double(i)) {
                    let focusMoves: [Substring: PaneDirection] = ["focus-left": .left, "focus-up": .up, "focus-right": .right, "focus-down": .down]
                    if let move = focusMoves[word] { AppModel.shared.focusPane(move) }
                    else { AppModel.shared.splitFocusedPane(word == "down" ? .down : .right) }
                    let m = AppModel.shared
                    NSLog("debug split %@ → panes %d, tabs %d, focused %@", String(word), m.selectedWorkspace?.paneCount ?? -1,
                          m.tabs.count, m.selectedTab?.title ?? "nil")
                }
            }
        }
        if let urls = env["SHEEPTERM_DEBUG_OPEN_URLS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                for text in urls.split(separator: " ") {
                    let saved = AppModel.shared.store.groups.flatMap(\.hosts).first { $0.name == text }         // a saved host by its name
                    if let host = saved ?? ConnectParser.parseConnectBox(String(text)) { AppModel.shared.open(host: host) }
                }
                if env["SHEEPTERM_DEBUG_SIDEBAR"] == "1" { AppModel.shared.sidebarShown = true }
            }
        }
        // SHEEPTERM_DEBUG_DESKTOP_STATS=1: the selected desktop's size, codecs, traffic and paints every 5 s.
        if env["SHEEPTERM_DEBUG_DESKTOP_STATS"] != nil {
            DesktopTabController.debugTrace = { NSLog("desktop trace: \($0)") }
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in MainActor.assumeIsolated {
                if case .desktop(let c)? = AppModel.shared.selectedTab?.content { c.pictureStats { NSLog("desktop: \($0)") } }
            } }
        }
        // SHEEPTERM_DEBUG_DESKTOP_ANSWERS="once -bad good": a Remote Desktop card answered on its own, one word every
        // 1.5 s: once / trust / cancel / again, state = what the card shows, else typed text;
        // key:<letters> / cmd:<letters> = real key events to the window, wherever its keyboard is (capitals with ⇧).
        // Throwaway servers only.
        if let answers = env["SHEEPTERM_DEBUG_DESKTOP_ANSWERS"] {
            for (i, word) in answers.split(separator: " ").map(String.init).enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3 + 1.5 * Double(i)) {
                    guard case .desktop(let c)? = AppModel.shared.selectedTab?.content else { return }
                    if word == "state" { NSLog("desktop card: \(c.isUp ? "up" : String(describing: c.card.model.page).prefix(160).description)"); return }
                    if word == "reconnect" { return c.connect() }
                    if word.hasPrefix("key:") || word.hasPrefix("cmd:"), let window = c.view.window {
                        NSLog("desktop keys: keyboard in \(type(of: window.firstResponder as Any)), up \(c.isUp)")
                        let codes: [Character: UInt16] = ["a": 0, "s": 1, "d": 2, "f": 3, "v": 9, "c": 8, "z": 6, "1": 18]
                        for letter in word.dropFirst(4) {
                            var flags: NSEvent.ModifierFlags = word.hasPrefix("cmd:") ? .command : []
                            if letter.isUppercase { flags.insert(.shift) }
                            for type in [NSEvent.EventType.keyDown, .keyUp] {
                                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                            characters: String(letter), charactersIgnoringModifiers: String(letter), isARepeat: false, keyCode: codes[Character(letter.lowercased())] ?? 0) { window.sendEvent(e) }
                            }
                        }
                        return
                    }
                    let action: ConnectionCardAction = switch word {
                    case "once": .answer(.trustOnce)
                    case "trust": .answer(.trust)
                    case "cancel": .close
                    case "again": .tryAgain
                    default: .answer(.text(word))
                    }
                    c.card.model.onAction?(action)
                }
            }
        }
        // SHEEPTERM_DEBUG_OPEN_FILES=n: Open Files on the selected SSH tab after n seconds
        // (screenshots of a Files tab riding that tab's connection).
        if let after = env["SHEEPTERM_DEBUG_OPEN_FILES"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { AppModel.shared.openFilesForSelectedTab() }
        }
        // SHEEPTERM_DEBUG_INDICATORS_PNG=<path>: the bottom bar's Wool and Packet
        // indicators, every phase, drawn by the real views (screenshots).
        if let path = env["SHEEPTERM_DEBUG_INDICATORS_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let phases: [(ConnectionIndicator.Phase, Color)] = [
                    (.connecting, Theme.warn), (.connected, Theme.ok), (.closed, Theme.destructive)]
                @MainActor func row(_ v: some View, _ name: String) -> some View {
                    HStack(spacing: 10) { v; Text(name); Spacer(); Text("Sun 2026-10-25 04:10:00") }
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dimText)
                        .padding(.horizontal, 12).frame(width: 440, height: 24).background(Theme.chrome)
                }
                let view = VStack(alignment: .leading, spacing: 6) {
                    ForEach(0..<3, id: \.self) { i in row(WoolIndicator(phase: phases[i].0, color: phases[i].1).opacity(ConnectionIndicator.brightness(phases[i].0)), "Wool") }
                    ForEach(0..<3, id: \.self) { i in row(PacketIndicator(phase: phases[i].0, color: phases[i].1).opacity(ConnectionIndicator.brightness(phases[i].0)), "Packet") }
                }.padding(12).background(Theme.tabActive)
                let host = NSHostingView(rootView: view)
                host.frame.size = host.fittingSize
                host.appearance = Theme.renderAppearance
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_SAFE_PASTE_PNG=<path>: the Safe Multi-line Paste sheet for
        // a sample clipboard (a hidden line break, an escape, a reload without a
        // final newline) on an offscreen terminal, rendered to a file.
        if let path = env["SHEEPTERM_DEBUG_SAFE_PASTE_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let host = SessionTerminalHost(safePaste: true)
                host.sessionLabel = env["SHEEPTERM_DEBUG_SAFE_PASTE_SESSION"]
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 640),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host.terminalView
                window.orderFront(nil)
                let sample = "conf t\ninterface 1/1/1\u{2028}description uplink\u{1B}[31m\nexit\nwrite memory\nreload"
                _ = host.shouldPaste(sample)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard let sheet = window.attachedSheet, let content = sheet.contentView else {
                        NSLog("debug safe paste: no sheet"); return
                    }
                    NSLog("debug safe paste: sheet %@", NSStringFromRect(sheet.frame))
                    if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                        content.cacheDisplay(in: content.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    host.cancelSafePaste(reason: .stopped)
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_SHOTS=<dir>: the 6.1 screens rendered off screen to
        // PNGs (What's New / Help pictures). Scratch runs with sample data only:
        // a `.shots` bundle id, CFFIXED_USER_HOME, SHEEPTERM_MEMORY_KEYCHAIN=1.
        if let dir = env["SHEEPTERM_DEBUG_SHOTS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { DebugShots.render(to: dir) }
        }
        // SHEEPTERM_DEBUG_SETTINGS_PNG=<path>: Settings ▸ General rendered to a
        // file (screenshots). Scratch runs only.
        if let path = env["SHEEPTERM_DEBUG_SETTINGS_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let host = NSHostingView(rootView: GeneralSettingsView().frame(width: 560, height: 900))
                host.appearance = Theme.renderAppearance
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 560, height: 900),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_FILESERVER="tftp ssh ftp" starts those servers and
        // opens the File Server popover (scratch runs / screenshots only).
        if let servers = env["SHEEPTERM_DEBUG_FILESERVER"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                // SHEEPTERM_DEBUG_SERVE_FILE=<path>: the file a device may pull.
                if let file = env["SHEEPTERM_DEBUG_SERVE_FILE"] { FileServerModel.shared.setServedFile(URL(fileURLWithPath: file)) }
                if let v = env["SHEEPTERM_DEBUG_PICKED_VENDOR"].flatMap(Vendor.init(rawValue:)) { FileServerModel.shared.pickedVendor = v }
                for name in servers.split(separator: " ") {
                    if let kind = FileServerModel.Server(rawValue: String(name)) { FileServerModel.shared.start(kind) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    // …or, with SHEEPTERM_DEBUG_FILESERVER_PNG=<path>, renders the
                    // popover to that file instead (no screen capture needed).
                    if let path = env["SHEEPTERM_DEBUG_FILESERVER_PNG"] {
                        if let tab = AppModel.shared.selectedTab, let vendor = env["SHEEPTERM_DEBUG_VENDOR"].flatMap(Vendor.init(rawValue:)) {
                            AppModel.shared.setHighlightVendorForTabOnly(vendor, tabID: tab.id)
                        }
                        let host = NSHostingView(rootView: FileServerPopover().environmentObject(AppModel.shared)
                            .background(Theme.chrome))
                        host.appearance = Theme.renderAppearance
                        let size = host.fittingSize
                        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
                                              styleMask: .borderless, backing: .buffered, defer: false)
                        window.appearance = Theme.renderAppearance
                        window.backgroundColor = NSColor(Theme.chrome)
                        window.contentView = host
                        window.orderFront(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            host.frame.size = host.fittingSize
                            window.setContentSize(host.fittingSize)
                            host.layoutSubtreeIfNeeded()
                            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                                host.cacheDisplay(in: host.bounds, to: rep)
                                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                            }
                            window.orderOut(nil)
                        }
                    } else {
                        FileServerModel.shared.popoverShown = true
                    }
                }
            }
        }
        // SHEEPTERM_DEBUG_HOME_PNG=<path>: Home's tile grid (6.1 (4)) on sample
        // hosts held in memory, rendered off screen. Scratch runs only
        // (CFFIXED_USER_HOME, SHEEPTERM_MEMORY_KEYCHAIN=1).
        if let path = env["SHEEPTERM_DEBUG_HOME_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let store = AppModel.shared.store
                func ssh(_ name: String, _ ip: String) -> Host { Host(name: name, kind: .ssh, address: ip) }
                var core = HostGroup(name: "Core", hosts: [ssh("Core-SW1", "10.0.0.1"), ssh("Core-SW2", "10.0.0.2"),
                                                           ssh("Dist-SW1", "10.0.1.1"), ssh("Dist-SW2", "10.0.1.2")])
                var fw = HostGroup(name: "Firewalls", hosts: [ssh("FortiGate-HQ", "192.168.222.1"), ssh("FortiGate-DR", "192.168.223.1"),
                                                              ssh("PA-Edge", "203.0.113.1")])
                var access = HostGroup(name: "Head Office", hosts: (1...4).map { ssh("HO-SW\($0)", "10.0.2.\($0)") })
                var bldg = HostGroup(name: "Building A", hosts: (1...6).map { ssh("BldgA-SW\($0)", "10.0.3.\($0)") }, parentID: access.id)
                var floor = HostGroup(name: "Floor 2", hosts: (1...3).map { ssh("F2-AP\($0)", "10.0.4.\($0)") }, parentID: bldg.id)
                core.icon = .rack; fw.icon = .shield; access.icon = .building; bldg.icon = .building; floor.icon = .wifi
                store.groups = [core, fw, access, bldg, floor]
                // A fixed order (6.2 (2)): two renders of the same board compare pixel for pixel.
                store.recents = Array((fw.hosts + access.hosts.prefix(2) + core.hosts + access.hosts.dropFirst(2)).prefix(12))
                let board: [HomePlan.Widget] = [
                    .init(source: .recent, size: .large), .init(source: .group(core.id), size: .medium),
                    .init(source: .group(fw.id), size: .small), .init(source: .types([HostType.ssh.rawValue]), size: .small),
                    .init(source: .group(fw.id), size: .wide), .init(source: .group(access.id), size: .medium),
                    .init(source: .group(bldg.id), size: .small), .init(source: .group(floor.id), size: .small),
                    .init(source: .group(bldg.id), size: .medium),
                ]
                // The board goes into the ARGUMENT domain — read first, never
                // saved: a scratch home does not move the preferences, and
                // this hook used to write the sample board over the user's own.
                var volatile = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                // SHEEPTERM_DEBUG_HOME_DEFAULT=1: the board a new Mac gets, not the sample one.
                // SHEEPTERM_DEBUG_HOME_WORKSPACE=1: a Workspace tile (6.1 (33)); "<path>-inside.png" = the tile inside a group.
                if env["SHEEPTERM_DEBUG_HOME_WORKSPACE"] == "1" {
                    let sample: [HomePlan.Widget] = [.init(source: .workspace(WorkspacePlan.defaultID), size: .large),
                                                     .init(source: .recent, size: .large),
                                                     .init(source: .workspace(WorkspacePlan.defaultID), size: .wide)]
                    volatile[HomePlan.storageKey] = HomePlan.save(sample)
                    volatile[HomePlan.newerKey] = HomePlan.saveNewer(sample)
                    volatile[WorkspacePlan.storageKey] = WorkspacePlan.save(WorkspacePlan())
                    volatile[WorkspacePlan.selectionKey] = WorkspacePlan.allValue
                } else if env["SHEEPTERM_DEBUG_HOME_WIDGETS"] == "1" {
                    // SHEEPTERM_DEBUG_HOME_WIDGETS=1: every widget that is not a host list, each in a small and a larger tile (6.2 (2)).
                    let kinds = HomePlan.extraSources
                    let sample = kinds.map { HomePlan.Widget(source: $0, size: .small) }
                        + kinds.map { HomePlan.Widget(source: $0, size: HomePlan.defaultSize($0) == .small ? .medium : HomePlan.defaultSize($0)) }
                    volatile[HomePlan.storageKey] = HomePlan.save(sample)
                } else if env["SHEEPTERM_DEBUG_HOME_DEFAULT"] == "1" {
                    volatile[HomePlan.storageKey] = HomePlan.save(HomePlan.defaultWidgets(groups: store.groups))
                } else {
                    volatile[HomePlan.storageKey] = HomePlan.save(board)
                }
                UserDefaults.standard.setVolatileDomain(volatile, forName: UserDefaults.argumentDomain)
                if env["SHEEPTERM_DEBUG_HOME_WORKSPACE"] == "1" {
                    let inside = WorkspaceTile(workspace: WorkspacePlan.defaultID, size: .large, start: bldg.id)
                        .environmentObject(AppModel.shared)
                        .padding(12).frame(width: 340, height: HomePlan.Size.large.height, alignment: .topLeading)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.chrome))
                        .padding(16).background(Theme.tabActive)
                    let tileHost = NSHostingView(rootView: inside)
                    tileHost.appearance = Theme.renderAppearance
                    tileHost.frame = NSRect(origin: .zero, size: tileHost.fittingSize)
                    let tileWindow = NSWindow(contentRect: NSRect(x: -6000, y: -4000, width: tileHost.frame.width, height: tileHost.frame.height),
                                              styleMask: .borderless, backing: .buffered, defer: false)
                    tileWindow.appearance = Theme.renderAppearance
                    tileWindow.contentView = tileHost
                    tileWindow.orderFront(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if let rep = tileHost.bitmapImageRepForCachingDisplay(in: tileHost.bounds) {
                            tileHost.cacheDisplay(in: tileHost.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + "-inside.png"))
                        }
                        tileWindow.orderOut(nil)
                    }
                }
                let width = CGFloat(Double(env["SHEEPTERM_DEBUG_HOME_WIDTH"] ?? "") ?? 900)
                let height = CGFloat(Double(env["SHEEPTERM_DEBUG_HOME_HEIGHT"] ?? "") ?? 980)
                // SHEEPTERM_DEBUG_HOME_EDIT=1: Edit Home on (6.2 (2)).
                let view = HomeView(editing: env["SHEEPTERM_DEBUG_HOME_EDIT"] == "1").environmentObject(AppModel.shared).frame(width: width, height: height)
                    .background(Theme.tabActive)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame = NSRect(x: 0, y: 0, width: width, height: height)
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: width, height: height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_BROADCAST_PNG=<path>: the Broadcast sheet with several
        // lines in its box (6.1 (51)), rendered off screen. Scratch runs only.
        // SHEEPTERM_DEBUG_BROADCAST_PNG=<dir>: Broadcast (with and
        // without tabs), Send Snippet… and Edit Snippets, sample data, off screen.
        if let dir = env["SHEEPTERM_DEBUG_BROADCAST_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let model = AppModel.shared
                model.snippetStore.snippets = [
                    Snippet(name: "Interface summary", text: "show interfaces status | include connected"),
                    Snippet(name: "Create VLAN", text: "configure terminal\nvlan {{id}}\n   name {{name=users}}\nend"),
                    Snippet(name: "Neighbours", text: "show lldp neighbors"),
                    Snippet(name: "OSPF check", text: "show ip ospf neighbor"),
                    Snippet(name: "Save config", text: "write memory"),
                    Snippet(name: "Version", text: "show version | include uptime|Version"),
                ]
                let tabs = ["core-sw1", "core-sw2", "access-3f-01", "access-3f-02", "fw-branch"].map {
                    BroadcastPlan.Candidate(id: UUID(), title: $0, kind: .ssh, status: "ssh2 · aes256-gcm · ed25519")
                }
                let lines = "configure terminal\nvlan 10\n   name users\nvlan 20\n   name servers\nend\nshow vlan"
                let hostRows = "Name\tHost / IP\tGroup\tType\ncore-sw1\t10.20.0.1\tCore\tssh\ncore-sw2\t10.20.0.2\tCore\tssh\naccess-3f-01\tadmin@10.20.3.1\tFloor 3\tssh\nfw-branch\t10.30.0.254\t\tssh\nconsole-1\t10.20.0.50:2001\tCore\ttelnet"
                let shots: [(String, AnyView, NSSize)] = [
                    ("broadcast-tabs", AnyView(BroadcastSheet(text: lines, samples: tabs)), NSSize(width: 500, height: 200)),
                    ("broadcast-empty", AnyView(BroadcastSheet(samples: [])), NSSize(width: 500, height: 200)),
                    ("snippet-picker", AnyView(SnippetPickerSheet(request: SnippetPickRequest(tabID: UUID()))), NSSize(width: 360, height: 160)),
                    ("snippets-edit", AnyView(SnippetsSheet()), NSSize(width: 500, height: 200)),
                    ("snippets-new", AnyView(SnippetsSheet(newText: "show ip route summary")), NSSize(width: 500, height: 200)),
                    ("addhosts", AnyView(AddHostsSheet(request: AddHostsRequest(groupID: nil, debugPaste: hostRows))), NSSize(width: 780, height: 320)),
                    ("addhosts-empty", AnyView(AddHostsSheet(request: AddHostsRequest(groupID: nil))), NSSize(width: 780, height: 320)),
                ]
                for (name, view, size) in shots {
                    let host = NSHostingView(rootView: view.background(Theme.tabActive).environmentObject(model))
                    host.appearance = Theme.renderAppearance
                    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = Theme.renderAppearance
                    window.contentView = host
                    window.setContentSize(size)
                    window.orderFront(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        host.layoutSubtreeIfNeeded()
                        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                            host.cacheDisplay(in: host.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
                        }
                        window.orderOut(nil)
                    }
                }
                // Each over the app's own window, at true scale: a picture of the
                // sheet alone is shown enlarged and reads as far too big.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    guard let main = NSApp.windows.first(where: { isMainTerminalWindow($0) }), let content = main.contentView?.superview ?? main.contentView,
                          let base = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
                    content.cacheDisplay(in: content.bounds, to: base)
                    for (name, _, size) in shots {
                        guard let sheet = NSImage(contentsOfFile: dir + "/" + name + ".png") else { continue }
                        let area = content.bounds.size
                        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width) * 2, pixelsHigh: Int(area.height) * 2,
                                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
                        out.size = area
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
                        base.draw(in: NSRect(origin: .zero, size: area))
                        NSColor.black.withAlphaComponent(0.35).setFill()
                        NSRect(origin: .zero, size: area).fill(using: .sourceOver)
                        let spot = NSRect(x: (area.width - size.width) / 2, y: (area.height - size.height) / 2, width: size.width, height: size.height)
                        let edge = NSBezierPath(roundedRect: spot, xRadius: 10, yRadius: 10)
                        NSGraphicsContext.saveGraphicsState()
                        edge.addClip()
                        sheet.draw(in: spot)
                        NSGraphicsContext.restoreGraphicsState()
                        NSColor.white.withAlphaComponent(0.18).setStroke()
                        edge.stroke()
                        NSGraphicsContext.restoreGraphicsState()
                        try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/app-" + name + ".png"))
                    }
                }
                // The real sheet on the real window: can its edges be dragged?
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    model.showBroadcast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        let sheet = NSApp.windows.compactMap(\.attachedSheet).first
                        let before = sheet?.frame.size ?? .zero
                        sheet?.setContentSize(NSSize(width: 900, height: 560))
                        sheet?.contentView?.layoutSubtreeIfNeeded()
                        let large = sheet?.frame.size ?? .zero
                        sheet?.setContentSize(NSSize(width: 300, height: 150))
                        sheet?.layoutIfNeeded()
                        let text = "large \(large) smallest \(sheet?.frame.size ?? .zero) before \(before) content \(sheet?.contentView?.subviews.first?.frame.size ?? .zero) resizable \(sheet?.styleMask.contains(.resizable) == true) size \(sheet?.frame.size ?? .zero) min \(sheet?.contentMinSize ?? .zero) max \(sheet?.contentMaxSize ?? .zero)"
                        try? text.write(toFile: dir + "/sheet.txt", atomically: true, encoding: .utf8)
                    }
                }
            }
        }
        // SHEEPTERM_DEBUG_TOOLS_PNG=<path>: 6.1 (9)'s floating cards (a stopwatch with
        // laps, Rack Fill) and the Add Hosts examples, rendered off screen. Scratch runs only.
        if let path = env["SHEEPTERM_DEBUG_TOOLS_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let id = UUID()
                let start = Date().addingTimeInterval(-767.3)
                FloatingTools.shared.update(id) { w in
                    w.start(at: start)
                    w.lap(at: start.addingTimeInterval(155), note: "Upgrade")
                    w.lap(at: start.addingTimeInterval(517), note: "Down")
                    w.lap(at: start.addingTimeInterval(767), note: "Up")
                }
                let view = HStack(alignment: .top, spacing: 20) {
                    VStack(spacing: 20) {
                        StopwatchCard(session: id).fixedSize().popupChrome()
                        RackFillCard().fixedSize().popupChrome()
                    }
                    ImportExamples().popupChrome()
                }
                .padding(24).background(Theme.tabActive).environmentObject(AppModel.shared)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    host.frame.size = host.fittingSize
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_SEARCHROW_PNG=<path>: the sidebar's search row beside the
        // workspace chip at 200, 232 and 233 pt (6.1 (54)). Scratch runs only.
        if let path = env["SHEEPTERM_DEBUG_SEARCHROW_PNG"], PasswordVault.usesMemoryKeychain {
            var volatile = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            // General alone: the chip shows anyway (6.1 (57)).
            volatile[WorkspacePlan.storageKey] = WorkspacePlan.save(WorkspacePlan())
            volatile[WorkspacePlan.selectionKey] = WorkspacePlan.defaultID.uuidString
            UserDefaults.standard.setVolatileDomain(volatile, forName: UserDefaults.argumentDomain)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let store = AppModel.shared.store
                let view = HStack(alignment: .top, spacing: 16) {
                    ForEach([200.0, 232.0, 233.0], id: \.self) { width in
                        SidebarView(store: store).frame(width: width, height: 110)
                    }
                }
                .padding(16).background(Theme.tabActive).environmentObject(AppModel.shared)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_WORKSPACE_PNG=<path>: 6.1 (16)–(18) — the sidebar of the
        // scratch HOME's hosts.json at the width its tree asks for (seven
        // levels, the workspace picker), and an Add Hosts preview. Scratch runs only.
        if let path = env["SHEEPTERM_DEBUG_WORKSPACE_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let store = AppModel.shared.store
                let groups = store.groups
                let rows = AddHostsPreview.rows([
                    .init(name: "fw-02", address: "10.0.1.2", section: "DC 1/Rack A"),
                    .init(name: "ap-floor2", address: "10.0.2.1", section: "DC 1/Rack B"),
                    .init(name: "dup-core", address: groups.first?.hosts.first?.address ?? "10.0.0.1"),
                ])
                let top = AddHostsPreview.tree(rows: rows, root: groups.first?.id, newName: "", groups: groups)
                let paste = "Name\tHost / IP\tGroup\tType\nfw-02\tadmin@10.0.1.2\tDC 1/Rack A\tssh\nap-floor2\t10.0.2.1\tDC 1/Rack B\tssh\ndup-core\t\(groups.first?.hosts.first?.address ?? "10.0.0.1")\t\tssh\nconsole\t10.0.0.50:2001\tDC 1\ttelnet"
                let sheet = AddHostsSheet(request: AddHostsRequest(groupID: groups.first?.id, debugPaste: paste))
                    .environmentObject(AppModel.shared)
                let sheetHost = NSHostingView(rootView: sheet)
                sheetHost.appearance = Theme.renderAppearance
                sheetHost.frame.size = sheetHost.fittingSize
                let sheetWindow = NSWindow(contentRect: NSRect(x: -6000, y: -4000, width: sheetHost.frame.width, height: sheetHost.frame.height),
                                           styleMask: .borderless, backing: .buffered, defer: false)
                sheetWindow.appearance = Theme.renderAppearance
                sheetWindow.contentView = sheetHost
                sheetWindow.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    sheetHost.layoutSubtreeIfNeeded()
                    if let rep = sheetHost.bitmapImageRepForCachingDisplay(in: sheetHost.bounds) {
                        sheetHost.cacheDisplay(in: sheetHost.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-addhosts.png")))
                    }
                    sheetWindow.orderOut(nil)
                }
                let view = HStack(alignment: .top, spacing: 20) {
                    SidebarSlot(store: store).frame(height: 640)
                    AddHostsPreviewNode(node: top, all: top.flattened, active: nil, move: { _, _ in }, select: { _ in })
                        .padding(8).frame(width: 230, alignment: .topLeading)
                        .background { ControlFill(zone: .sheet, cornerRadius: 6) }
                }
                .padding(24).background(Theme.tabActive).environmentObject(AppModel.shared)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_ADDHOST_PNG=<path>: 6.1 (10)'s Add Host — the type tabs
        // under the title, the badge before the Name — on SSH, Telnet and Web.
        if let path = env["SHEEPTERM_DEBUG_ADDHOST_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let view = HStack(alignment: .top, spacing: 20) {
                    ForEach([ConnectionKind.ssh, .telnet, .web], id: \.self) { kind in
                        AddHostSheet(kind: kind).frame(width: 470).background(Theme.tabActive)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding(24).environmentObject(AppModel.shared)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    host.frame.size = host.fittingSize
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_TOPBAR_PNG=<path>: the tab bar's icons before (font sizes)
        // and after `ChromeSymbol` (6.1 (10)), rendered off screen, 3×.
        if let path = env["SHEEPTERM_DEBUG_TOPBAR_PNG"], PasswordVault.usesMemoryKeychain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                func cell(_ v: some View) -> some View { v.modifier(ChromeIconBox(tint: nil, pressed: false, width: 26, height: 24)) }
                let view = VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 4) {
                        cell(PanelToggleGlyph(trailing: false, open: true))
                        cell(Image(systemName: "magnifyingglass").font(.system(size: 13)))
                        cell(Image(systemName: "house").font(.system(size: 12.5)))
                        cell(Image(systemName: "stopwatch").font(.system(size: 12.5)))
                        cell(Image(systemName: "square.grid.3x3.square").font(.system(size: 12.5)))
                    }
                    HStack(spacing: 4) {
                        cell(PanelToggleGlyph(trailing: false, open: true))
                        cell(ChromeSymbol("magnifyingglass"))
                        cell(ChromeSymbol("house"))
                        cell(ChromeSymbol("stopwatch"))
                        cell(ChromeSymbol("square.grid.3x3.square"))
                    }
                    TopBarView().frame(width: 420)
                    ForEach(ConnectionStage.allCases, id: \.rawValue) { stage in
                        StageTrack(current: stage, failed: false).fixedSize()
                    }
                }
                .padding(12).background(Theme.tabActive)
                .environmentObject(AppModel.shared)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let size = host.fittingSize
                    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 3), pixelsHigh: Int(size.height * 3),
                                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                    rep.size = size
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_CABLES_PNG=<path>: the console card with 1, 2, 5 and 8
        // cables (6.1 (3)), rendered off screen to a file.
        if let path = env["SHEEPTERM_DEBUG_CABLES_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let kinds = ["FTDI", "FTDI", "Prolific", "HPN Serial Port", "HPN Serial Port", "CH340", "FTDI", "Silicon Labs"]
                func card(_ n: Int) -> SerialArrivalCard.Card {
                    SerialArrivalCard.Card(generation: n, rows: (0..<n).map { i in
                        SerialArrivalCard.Row(path: "/dev/cu.usbserial-14\(i + 1)0", detail: "usbserial-14\(i + 1)0 · \(kinds[i])",
                                              baud: kinds[i] == "HPN Serial Port" ? 115_200 : 9600)
                    }, window: 0, remaining: 15, runningSince: nil)
                }
                let view = HStack(alignment: .bottom, spacing: 24) {
                    ForEach([1, 2, 5, 8], id: \.self) { n in
                        SerialArrivalCardContent(card: card(n), send: { _ in }, onConnect: { _ in }, onConnectAll: { _ in }).fixedSize()
                    }
                }
                .padding(24).background(Theme.chrome)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    host.frame.size = host.fittingSize
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_PREVIEW_PNG=<path>: 5.0 (60)'s visual changes in one
        // picture (Open File sheet, New SSH toggles, transfer rows, glyphs).
        if let path = env["SHEEPTERM_DEBUG_PREVIEW_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let rows = [
                    ServerTransfer(token: "a", peer: "192.168.222.254", name: "running-config.cfg", isUpload: true, done: 734_003, total: 1_048_576),
                    ServerTransfer(token: "b", peer: "192.168.222.254", name: "startup-config.cfg", isUpload: true, done: 18_220, total: 18_220, state: .done),
                    ServerTransfer(token: "c", peer: "192.168.222.1", name: "fortios.out", isUpload: false, done: 0, total: 0, state: .failed, detail: "file not found"),
                    ServerTransfer(token: "d", peer: "192.168.222.1", name: "fgt-backup.conf", isUpload: true, done: 40_000, total: 0),
                ]
                let view = HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 16) {
                        QuickConnectSheet(kind: .ssh, addOnly: false)
                        FileTransferSheet()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(rows) { TransferRow(transfer: $0) }
                        HStack(spacing: 14) {
                            FileServerGlyph(running: false).frame(width: 14, height: 12)
                            FileServerGlyph(running: true).frame(width: 14, height: 12)
                            FileServerGlyph(running: false).frame(width: 16, height: 13)
                            Text("off · on · Files tab header").foregroundStyle(Theme.dimText)
                        }
                    }
                    .font(.system(size: 11))
                    .frame(width: 330).padding(14).background(Theme.tabActive)
                }
                .padding(16).environmentObject(AppModel.shared).background(Theme.chrome)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    host.frame.size = host.fittingSize
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    NSLog("preview png: %@", NSStringFromRect(host.bounds))
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        // SHEEPTERM_DEBUG_STRIP_PNG=<path>: bottom-bar transfer strip drafts.
        if let path = env["SHEEPTERM_DEBUG_STRIP_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let strip = FileServerPlan.Strip(label: "running-config.cfg", fraction: 0.69, percent: "69%", size: "734 KB/1.1 MB")
                @MainActor func bar(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        HStack(spacing: 12) { content() }
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dimText)
                            .padding(.horizontal, 12).frame(width: 760, height: 24)
                            .background(Theme.chrome)
                            .overlay(alignment: .top) { Rectangle().fill(Theme.chromeLine).frame(height: 1) }
                    }
                }
                let glyph = FileServerGlyph(running: true, busy: false).frame(width: 14, height: 12)
                let view = VStack(alignment: .leading, spacing: 18) {
                    bar("A  name · bar · percent and size") {
                        Text(strip.label).foregroundStyle(Theme.tabText)
                        TransferBar(fraction: 0.69).frame(maxWidth: 220)
                        Text(strip.detail); Spacer(); glyph
                    }
                    bar("B  bar across the whole bar, text on the right") {
                        Text(strip.label).foregroundStyle(Theme.tabText)
                        TransferBar(fraction: 0.69)
                        Text(strip.detail); glyph
                    }
                    bar("C  compact, right side beside the glyph (other items stay)") {
                        Text("zsh — This Mac").foregroundStyle(Theme.dimText); Spacer()
                        Text(strip.label).foregroundStyle(Theme.tabText)
                        TransferBar(fraction: 0.69).frame(width: 90)
                        Text("69%  734 KB/1.1 MB"); glyph
                    }
                    bar("Done (4 s, then the bar comes back)") {
                        Image(systemName: "checkmark").foregroundStyle(Theme.ok)
                        Text("running-config.cfg").foregroundStyle(Theme.tabText)
                        Text("Success").foregroundStyle(Theme.ok); Spacer(); glyph
                    }
                    bar("Failed (4 s; ⓘ = reason on hover)") {
                        Image(systemName: "xmark").foregroundStyle(Theme.destructive)
                        Text("fortios.out").foregroundStyle(Theme.tabText)
                        Text("Failed").foregroundStyle(Theme.destructive)
                        Image(systemName: "info.circle"); Spacer(); glyph
                    }
                }
                .padding(16).background(Theme.tabActive)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = Theme.renderAppearance
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        if env["SHEEPTERM_DEBUG_SHEET"] == "transferlog" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.showTransferLog = true }
        }
        // SHEEPTERM_DEBUG_WHATSNEW_ART=<dir>: the What's New pictures, drawn
        // by the real views with sample data (start with SHEEPTERM_DEBUG_FILESERVER
        // + _SERVE_FILE + _MAC_IP + _VENDOR so the popover has a server, a
        // file and a command). Writes open-file.png and serve-file.png, and
        // (6.0 (13)) baud.png, panes.png, groups.png, file-server.png.
        if let dir = env["SHEEPTERM_DEBUG_WHATSNEW_ART"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                if let tab = AppModel.shared.selectedTab, let vendor = env["SHEEPTERM_DEBUG_VENDOR"].flatMap(Vendor.init(rawValue:)) {
                    AppModel.shared.setHighlightVendorForTabOnly(vendor, tabID: tab.id)
                }
                @MainActor func menuItem(_ title: String, on: Bool = false) -> some View {
                    Text(title)
                        .font(.system(size: 13))
                        .foregroundStyle(on ? Color.white : Theme.tabText)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .frame(width: 210, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5).fill(on ? Theme.accent : Color.clear))
                }
                @MainActor func line() -> some View { Rectangle().fill(Theme.chromeLine).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 10) }
                let plusMenu = VStack(alignment: .leading, spacing: 0) {
                    HStack { Spacer(); Image(systemName: "plus").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.tabText) }
                        .padding(.bottom, 8).padding(.trailing, 6)
                    VStack(alignment: .leading, spacing: 0) {
                        menuItem("New Terminal Tab"); line()
                        menuItem("New SSH Connection…"); menuItem("New Telnet Session…"); menuItem("New Serial Console…"); menuItem("New Web Tab"); line()
                        menuItem("New Ping Tab"); line()
                        menuItem("Open File…", on: true); menuItem("Serve File…"); line()
                        menuItem("Passwords…")
                    }
                    .padding(5)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Theme.controlFill))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Theme.chromeLine))
                }
                let openFile = HStack(alignment: .top, spacing: 28) {
                    plusMenu.frame(width: 230)
                    Image(systemName: "arrow.right").font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.dimText).padding(.top, 120)
                    FileTransferSheet(sample: "10.10.1.1", username: "admin").frame(width: SheetLayout.width)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.controlFill))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.chromeLine))
                }
                .padding(28)
                let bottomBar = HStack(spacing: 12) {
                    Text("ssh · admin@10.10.1.1"); Spacer()
                    TransferBar(fraction: 0.69).frame(width: 90)
                    Text("69%  734 KB/1.1 MB")
                    FileServerGlyph(running: true).frame(width: 14, height: 12)
                    Text("Sun 2026-10-25 09:41:00")
                }
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dimText)
                .padding(.horizontal, 12).frame(height: 24).background(Theme.chrome)
                .overlay(alignment: .top) { Rectangle().fill(Theme.chromeLine).frame(height: 1) }
                let serveFile = VStack(spacing: 18) {
                    FileServerPopover()
                        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.controlFill))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.chromeLine))
                    bottomBar.frame(width: 640)
                }
                .padding(28)
                @MainActor func write(_ v: some View, _ name: String) {
                    let host = NSHostingView(rootView: v.environmentObject(AppModel.shared).background(Theme.tabActive))
                    host.appearance = Theme.renderAppearance
                    host.frame.size = host.fittingSize
                    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = Theme.renderAppearance
                    window.contentView = host
                    window.orderFront(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        host.frame.size = host.fittingSize
                        window.setContentSize(host.fittingSize)
                        host.layoutSubtreeIfNeeded()
                        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                            host.cacheDisplay(in: host.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
                        }
                        window.orderOut(nil)
                    }
                }
                // Watching transfers: numbered callouts match the page's steps.
                @MainActor func badge(_ n: Int) -> some View {
                    Text("\(n)").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.tabActive)
                        .frame(width: 18, height: 18).background(Circle().fill(Theme.ok))
                }
                let rows = [
                    ServerTransfer(token: "a", peer: "10.10.1.1", name: "AOS-CX_10.13.swi", isUpload: false, done: 734_003, total: 1_100_000),
                    ServerTransfer(token: "b", peer: "10.10.1.1", name: "running-config.cfg", isUpload: true, done: 18_220, total: 18_220, state: .done),
                    ServerTransfer(token: "c", peer: "10.10.1.2", name: "backup.cfg", isUpload: false, done: 0, total: 0, state: .failed, detail: "file not found"),
                ]
                let tooltip = Text("67% · 734 KB of 1.1 MB · 10.10.1.1")
                    .font(.system(size: 11)).foregroundStyle(Color.black.opacity(0.85))
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.93)))
                    .shadow(radius: 2, y: 1)
                let panel = VStack(alignment: .leading, spacing: 10) {
                    TransferRow(transfer: rows[0])
                        .overlay(alignment: .topLeading) {
                            Image(systemName: "cursorarrow").font(.system(size: 14)).foregroundStyle(.white)
                                .shadow(radius: 1).offset(x: 12, y: 10)
                        }
                    tooltip.padding(.leading, 22).padding(.top, 2)
                    TransferRow(transfer: rows[1])
                    TransferRow(transfer: rows[2])
                }
                .frame(width: 300)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.controlFill))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.chromeLine))
                .overlay(alignment: .topTrailing) { badge(3).offset(x: 8, y: -8) }
                @MainActor func logLine(_ time: String, _ name: String, _ ok: Bool) -> some View {
                    HStack(spacing: 10) {
                        Text(time).monospacedDigit().foregroundStyle(Theme.dimText)
                        Text(name).lineLimit(1)
                        Spacer(minLength: 6)
                        Text(ok ? "Success" : "Failed").foregroundStyle(ok ? Theme.ok : Theme.destructive)
                    }
                    .font(.system(size: 11))
                }
                let logCard = VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(Theme.dimText)
                        Text("Transfer Log").font(.system(size: 12, weight: .semibold))
                    }
                    logLine("09:41:02", "running-config.cfg", true)
                    logLine("09:38:15", "backup.cfg", false)
                    logLine("09:30:47", "AOS-CX_10.12.swi", true)
                }
                .frame(width: 270)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Theme.controlFill))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.chromeLine))
                .overlay(alignment: .topTrailing) { badge(4).offset(x: 8, y: -8) }
                let bar = HStack(spacing: 12) {
                    Text("ssh · admin@10.10.1.1"); Spacer()
                    TransferBar(fraction: 0.67).frame(width: 90)
                        .overlay(alignment: .top) { badge(2).offset(y: -24) }
                    Text("67%  734 KB/1.1 MB")
                    FileServerGlyph(running: true).frame(width: 14, height: 12)
                        .overlay(alignment: .top) { badge(1).offset(y: -24) }
                    Text("Sun 2026-10-25 09:41:00")
                }
                .font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.dimText)
                .padding(.horizontal, 12).frame(height: 24).background(Theme.chrome)
                .overlay(alignment: .top) { Rectangle().fill(Theme.chromeLine).frame(height: 1) }
                let transfers = VStack(spacing: 34) {
                    HStack(alignment: .top, spacing: 22) { panel; logCard }
                    bar.frame(width: 660)
                }
                .padding(.horizontal, 28).padding(.top, 28).padding(.bottom, 20)
                write(openFile, "open-file.png")
                write(serveFile, "serve-file.png")
                write(transfers, "transfers.png")
                write(TransferLogView(), "log.png")

                // 6.0 (13) pages: sample names and a neutral `switch#` prompt only.
                @MainActor func term(_ lines: [String], width: CGFloat, height: CGFloat) -> some View {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Color(white: 0.86))
                    .padding(12).frame(width: width, height: height, alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.termBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Theme.ink.opacity(0.09)))
                }
                let baud = HStack(alignment: .top, spacing: 22) {
                    term(["", "", "", "Ã¿þ~x Û±¬ Ê%§ ¤æ", "ð÷ Ó«² ¶ýÌ ^ ¥Â ®", "ÿ¸ Ñ¼ ~Ã þ"], width: 330, height: 170)
                        .overlay(alignment: .topTrailing) {
                            BaudHintContent(reason: .garbled, rate: 115_200, onTry: {}, onDismiss: {}).fixedSize()
                        }
                    term(["", "", "", "▌"], width: 330, height: 170)
                        .overlay(alignment: .topTrailing) {
                            BaudHintContent(reason: .noResponse, rate: 115_200, onTry: {}, onDismiss: {}).fixedSize()
                        }
                }
                .padding(28)
                // The D3 split look, 3 × 3, a drop zone lit on one pane's right half.
                let names = ["core-1", "core-2", "edge-1", "access-1", "access-2", "access-3", "lab-1", "lab-2", "console"]
                @MainActor func card(_ i: Int, zone: Bool) -> some View {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle().fill(i == 8 ? Theme.warn : Theme.accent).frame(width: 7, height: 7)
                            Text(names[i]).font(.system(size: 11)).foregroundStyle(i == 4 ? Theme.tabText : Theme.dimText)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(i == 4 ? Theme.accent.opacity(0.2) : Theme.ink.opacity(0.06)))
                        Text("\(names[i])# ").font(.system(size: 11, design: .monospaced)).foregroundStyle(Color(white: 0.86))
                            .padding(.leading, 6)
                        Spacer(minLength: 0)
                    }
                    .padding(5)
                    .frame(width: 196, height: 92, alignment: .topLeading)
                    .background(RoundedRectangle(cornerRadius: PaneVeil.D3.cornerRadius, style: .continuous).fill(Theme.termBackground))
                    .overlay(RoundedRectangle(cornerRadius: PaneVeil.D3.cornerRadius, style: .continuous)
                        .stroke(i == 4 ? Theme.accent.opacity(0.6) : Theme.ink.opacity(0.09)))
                    .overlay(alignment: .trailing) {
                        if zone {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.accent.opacity(0.28))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.accent.opacity(0.8)))
                                .frame(width: 98)
                                .overlay { Image(systemName: "cursorarrow").font(.system(size: 14)).foregroundStyle(.white).shadow(radius: 1) }
                        }
                    }
                }
                let panes = VStack(spacing: PaneVeil.D3.gap) {
                    ForEach(0..<3, id: \.self) { row in
                        HStack(spacing: PaneVeil.D3.gap) {
                            ForEach(0..<3, id: \.self) { col in card(row * 3 + col, zone: row * 3 + col == 5) }
                        }
                    }
                }
                .padding(PaneVeil.D3.margin)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 6 / 255, green: 7 / 255, blue: 8 / 255)))
                .padding(28)
                // Nested groups: the real sidebar over the scratch hosts.json.
                let groups = SidebarView(store: AppModel.shared.store).frame(width: 270, height: 330)
                    .clipShape(RoundedRectangle(cornerRadius: 10)).padding(24)
                let fileServer = FileServerPopover()
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.controlFill))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.chromeLine))
                    .padding(28)
                write(baud, "baud.png")
                write(panes, "panes.png")
                write(groups, "groups.png")
                write(fileServer, "file-server.png")
            }
        }
        // SHEEPTERM_DEBUG_FAMILY_PNG=<path>: the File Server's no-family rows.
        if let path = env["SHEEPTERM_DEBUG_FAMILY_PNG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let view = VStack(alignment: .leading, spacing: 10) {
                    CommandRow(command: .init(kind: .pull, text: "tftp://10.10.1.10/AOS-CX_10.13.swi", verified: false), tabID: nil)
                    FamilyPickerRow(current: nil) { _ in }
                }
                .padding(14).frame(width: 360).background(Theme.controlFill)
                let host = NSHostingView(rootView: view)
                host.appearance = Theme.renderAppearance
                host.frame.size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: host.frame.width, height: host.frame.height),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                window.orderFront(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    host.layoutSubtreeIfNeeded()
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    window.orderOut(nil)
                }
            }
        }
        if env["SHEEPTERM_DEBUG_SHEET"] == "whatsnew" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.openWhatsNew() }
        }
        if env["SHEEPTERM_DEBUG_SHEET"] == "passwords" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.showCredentials = true }
        }
        if env["SHEEPTERM_DEBUG_SHEET"] == "newwebtab" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { AppModel.shared.newWebTab() }
        }
        if let sheet = env["SHEEPTERM_DEBUG_SHEET"], sheet.hasPrefix("addhost-") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.closeCurrentWorkspace()
                let kind: ConnectionKind = sheet == "addhost-web" ? .web : sheet.hasSuffix("telnet") ? .telnet : sheet.hasSuffix("rdp") ? .rdp : sheet.hasSuffix("vnc") ? .vnc : .ssh
                AppModel.shared.quickConnect = QuickConnectRequest(kind: kind,
                                                                   addOnly: !sheet.hasPrefix("addhost-new"))
            }
        }
        if let name = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_SHARE_GROUP"], !name.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppModel.shared.closeCurrentWorkspace()   // no local-shell prompt behind the sheet in screenshots
                if let group = AppModel.shared.store.groups.first(where: { $0.name == name }) {
                    AppModel.shared.showShareLink(groupID: group.id)
                }
            }
        }
#endif
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        true
    }

    /// Closing the window has to reach the same guard ⌘Q does.
    ///
    /// A SwiftUI WindowGroup does NOT terminate the app when its last window
    /// closes — measured on this macOS: the process stayed alive with zero
    /// windows and applicationShouldTerminate was never called. So the red
    /// button used to take the window away while every SSH/serial session kept
    /// running invisibly, no question asked, and every open log kept its
    /// unflushed tail.
    ///
    /// Returning true routes that close through applicationShouldTerminate —
    /// but the question then arrives AFTER the window has gone, and cancelling
    /// left the app windowless, which SwiftUI answered by putting a window back
    /// and closing it again: the alert came back in a loop with Quit as the
    /// only way out. So the question is asked in `MainWindowCloseGuard` BEFORE
    /// the window closes, and by the time AppKit gets here the answer is
    /// already known. This still matters for the ordinary case: with no live
    /// session there is nothing to ask, the window closes, and the app should
    /// go with it rather than linger invisibly.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// ⌘Q (and closing the last window, which terminates the app) must not
    /// silently drop live sessions — a half-finished configuration on a
    /// console port is exactly the thing you cannot get back. Local shells
    /// don't count: those are cheap to reopen and Terminal.app doesn't ask
    /// about them either.
    /// Set by `MainWindowCloseGuard` when the user has already answered this
    /// question at the close button. Asking twice for one gesture is what an
    /// app does when nobody joined its two exits up.
    static var quitAlreadyConfirmed = false

    enum QuitAnswer { case nothingToAsk, quit, cancel }

    /// The one place the "sessions are still open" question is asked.
    ///
    /// This one DOES block a logout or a restart, and should: it is a question
    /// whose answer changes what happens, macOS supports an app stopping a
    /// logout for exactly that reason, and a restart that silently kills a
    /// half-finished `configure terminal` is the outcome the question exists to
    /// prevent. `AppModel.reportUnflushedLogs` is the opposite case — it
    /// reports, decides nothing, and is suppressed during a logout. Do not make
    /// these two consistent with each other; the difference is the point.
    static func askAboutLiveSessions() -> QuitAnswer {
        // A device pulling from (or pushing to) the File Server counts too:
        // quitting cuts that transfer just the same.
        var titles = AppModel.shared.liveRemoteSessions.map(\.title)
        if FileServerModel.shared.inFlight > 0 { titles.append(String(localized: "File Server transfer")) }
        let live = titles
        guard !live.isEmpty else { return .nothingToAsk }
        let alert = SheepAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Quit SheepTerm? \(live.count) sessions are still open.")
        let names = live.prefix(8).map { "• \($0)" }.joined(separator: "\n")
        let more = live.count > 8 ? "\n• " + String(localized: "and \(live.count - 8) more") : ""
        alert.informativeText = (live.count == 1 ? String(localized: "Quitting closes it right away.")
                                                 : String(localized: "Quitting closes them right away."))
            + "\n\n\(names)\(more)"
        let quit = alert.addButton(withTitle: String(localized: "Quit"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        // Cancel is the default: Return must never be the key that drops a
        // live session, and Escape maps to it as well.
        quit.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        // Red, as a button that drops live sessions should look (SheepAlert
        // paints `hasDestructiveAction`); it is still not the default.
        quit.hasDestructiveAction = true
        return alert.sheepStyled().runModal() == .alertFirstButtonReturn ? .quit : .cancel
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.quitAlreadyConfirmed {
            Self.quitAlreadyConfirmed = false
            AppModel.shared.shutdownSessionsForQuit()
            return .terminateNow
        }
        switch Self.askAboutLiveSessions() {
        case .cancel:
            return .terminateCancel
        case .nothingToAsk, .quit:
            // Stop and flush BEFORE terminating: the async log close that a tab
            // close uses never ran when the process simply exited, so the tail
            // of every open log was lost.
            AppModel.shared.shutdownSessionsForQuit()
            return .terminateNow
        }
    }

}

@main
struct SheepTermApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    init() {
        AppLanguage.applySystemFallback()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 1100, height: 680)
        .windowStyle(.hiddenTitleBar)
        // The app delegate handles opened .sheepterm files; without this the
        // WindowGroup ALSO answers the open request by spawning a second
        // window for the "document" — and SheepTerm is single-window on
        // purpose. An empty match set means this scene handles no external
        // events, so no extra window is ever created for one.
        .handlesExternalEvents(matching: [])
        .commands {
            SheepTermCommands()
        }

        // File ▸ Logs… (6.1): the session logs, in a window of their own.
        Window("Logs", id: LogsView.windowID) {
            LogsView()
                .environmentObject(model)
        }
        .defaultSize(width: 560, height: 620)

        // Help ▸ SheepTerm Guide (6.1): the manual, real pictures of the app.
        Window("SheepTerm Guide", id: ManualView.windowID) {
            ManualView()
        }
        .defaultSize(width: 920, height: 680)

        Settings {
            SettingsView()
        }
    }
}

/// Tracks whether the app's main window (fullSizeContentView) is key, and
/// whether anything of the app is on screen at all.
/// Asks about live sessions BEFORE the window is taken away.
///
/// `applicationShouldTerminateAfterLastWindowClosed` gets the question only
/// after AppKit has already closed the window, and answering Cancel then left
/// the app with no window at all — which SwiftUI answered by putting one back
/// and closing it again, so the alert returned in a loop whose only exit was
/// Quit. Refusing the close is what Cancel should mean: nothing happened, the
/// window is still there, the session is still up.
///
/// SwiftUI owns the window's delegate, so this one stands in front of it and
/// forwards every message it does not implement — `windowShouldClose` is the
/// only one it answers itself.
@MainActor
final class MainWindowCloseGuard: NSObject, NSWindowDelegate {
    static let shared = MainWindowCloseGuard()

    /// SwiftUI's delegate. `nonisolated(unsafe)` because the two forwarding
    /// overrides below cannot be main-actor (they override nonisolated
    /// NSObject methods); AppKit only ever sends them on the main thread.
    private nonisolated(unsafe) var forwardTo: (any NSWindowDelegate)?
    private weak var guarded: NSWindow?

    func attach(to window: NSWindow) {
        guard isMainTerminalWindow(window), window.delegate !== self else { return }
        forwardTo = window.delegate
        guarded = window
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === guarded else { return true }
        switch AppDelegate.askAboutLiveSessions() {
        case .nothingToAsk:
            return true             // nothing to lose; the app quits with the window
        case .cancel:
            return false            // the window stays exactly as it was
        case .quit:
            // Already answered — do not ask again on the way through
            // applicationShouldTerminate.
            AppDelegate.quitAlreadyConfirmed = true
            NSApp.terminate(nil)
            return false
        }
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return forwardTo?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwardTo
    }
}

/// Window-scoped commands (Close Tab) disable themselves while Settings or
/// a panel is key, the status-bar sheep pause their animation while the
/// window isn't key, and the clock stops ticking while nothing is visible.
@MainActor
final class MainWindowKeyMonitor: NSObject, ObservableObject {
    static let shared = MainWindowKeyMonitor()
    @Published private(set) var isKey = true
    /// False while every window is occluded (hidden, minimized, fully
    /// covered). Unlike `isKey` this stays true for a visible-but-inactive
    /// window — a clock the user can still see must keep the right time;
    /// one nobody can see must not wake the app once a second.
    @Published private(set) var isVisible = true
    /// A sheet is up on the main window (`SheetGate`): the menu commands that
    /// present a sheet are disabled. Not `!isKey` — Logs or the Guide in
    /// front must still be able to open Add Host on the window behind.
    @Published private(set) var sheetUp = false

    private override init() {
        super.init()
        isVisible = NSApp?.occlusionState.contains(.visible) ?? true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationOcclusionDidChange(_:)),
            name: NSApplication.didChangeOcclusionStateNotification,
            object: nil
        )
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateDidChange(_:)),
                name: name,
                object: nil
            )
        }
        for name in [NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowSheetDidChange(_:)),
                name: name,
                object: nil
            )
        }
    }

    @objc private func windowSheetDidChange(_ note: Notification) {
        let onMain = (note.object as? NSWindow).map(isMainTerminalWindow) ?? false
        let next = SheetGate.sheetUp(after: note.name == NSWindow.willBeginSheetNotification ? .willBegin : .didEnd,
                                     onMainWindow: onMain, was: sheetUp)
        if next != sheetUp { sheetUp = next }
    }

    /// AppKit posts application/window lifecycle notifications on the main
    /// thread. Selector observation keeps the Objective-C boundary at the
    /// framework edge instead of transferring a non-Sendable Notification
    /// through a @Sendable closure.
    @objc private func applicationOcclusionDidChange(_ note: Notification) {
        isVisible = NSApp?.occlusionState.contains(.visible) ?? true
    }

    @objc private func windowKeyStateDidChange(_ note: Notification) {
        // fullSizeContentView alone is NOT the main window: a SwiftUI sheet
        // carries it too, and so does the AuthPrompt panel. Both used to
        // report themselves key, which left File → Close Tab (⇧⌘W) enabled
        // while a sheet was up — pressing it closed a tab behind the sheet,
        // the exact thing the disabled() guard exists to prevent. Use the same
        // predicate syncFullscreen does.
        guard let window = note.object as? NSWindow,
              isMainTerminalWindow(window) else { return }
        isKey = note.name == NSWindow.didBecomeKeyNotification
    }
}

/// All menu commands live here so checkmarks (logging, device family,
/// terminal theme, …) update live — the struct observes AppModel.
struct SheepTermCommands: Commands {
    @ObservedObject private var model = AppModel.shared
    @ObservedObject private var mainWindowKey = MainWindowKeyMonitor.shared
    @ObservedObject private var aiPanel = AIPanelChrome.shared
    @AppStorage(GroupTree.groupColorsKey) private var groupColors = GroupTree.groupColorsDefault
    @AppStorage(SidebarLaunch.key) private var sidebarAtLaunch = false
    @AppStorage(SidebarKeepOpen.key) private var sidebarStaysOpen = false
    // Settings ▸ Optimization ▸ Features (6.0 (29)): off = the menu item is gone.
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage(OptimizationPlan.Feature.telnet.key) private var telnetOn = true
    @AppStorage(OptimizationPlan.Feature.serial.key) private var serialOn = true
    @AppStorage(OptimizationPlan.Feature.deviceFamilies.key) private var familiesOn = true
    @AppStorage(OptimizationPlan.Feature.broadcast.key) private var broadcastOn = true
    @AppStorage(OptimizationPlan.Feature.jumpServers.key) private var jumpOn = true
    @AppStorage(HostBadgeStyle.key) private var badgeStyle = HostBadgeStyle.coloured
    @AppStorage("showRecents") private var showRecents = true

    /// Highlighting only means something for a remote session. On a local
    /// shell the Device Family menu still opened and still moved its
    /// checkmark, while nothing whatsoever happened — the status bar has
    /// always hidden the same control for a local tab. Toggle Highlighting
    /// (and its ⌘⇧H) was live in the same two dead cases: a local tab, and no
    /// tab at all, where `toggleHighlightCurrent` returns without doing
    /// anything.
    private var isRemoteSessionSelected: Bool {
        switch model.selectedTab?.content {
        case .ssh, .serial: return true
        case .local, .web, .files, .ping, .desktop, nil: return false
        }
    }

    private var isWebSelected: Bool {
        if case .web? = model.selectedTab?.content { return true }
        return false
    }

    /// A sheet is up on the main window: every command that presents one is
    /// off (`SheetGate`), so ⌘N can neither replace a half-typed form nor
    /// queue a second sheet that pops up once the first closes.
    private var sheetUp: Bool { mainWindowKey.sheetUp }

    /// View → Terminal Font: one checkable item per family.
    private func fontToggles(_ families: [String]) -> some View {
        ForEach(families, id: \.self) { family in
            Toggle(family, isOn: Binding(
                get: { model.terminalFontFamily == family },
                set: { _ in model.terminalFontFamily = family }
            ))
        }
    }

    var body: some Commands {
        // One window only: a second window would share AppModel.shared and
        // the same TerminalView instances, blanking/reparenting views
        // between windows. Remove the default File → New Window (⌘N).
        CommandGroup(replacing: .newItem) { }

        // SheepTerm menu, under About. No shortcut: nothing obvious is free
        // and an update check is not an every-day keystroke.
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { AppUpdater.shared.checkNow() }
        }

        // Help ▸ What's New… — any time, no shortcut (the window also opens
        // on its own once per release, WhatsNewPlan).
        // The guide takes the place of macOS's own "Help" item (which only
        // said help is not available) and its ⌘?.
        CommandGroup(replacing: .help) {
            Button("SheepTerm Guide") { openWindow(id: ManualView.windowID) }
                .keyboardShortcut("?", modifiers: .command)
            // Adding Hosts… left Help (the user, 6.1 (2)): the Guide covers it.
            Button("What's New…") { model.openWhatsNew() }
                .disabled(sheetUp)
        }

        CommandGroup(after: .newItem) {
            Button("Quick Connect…") { model.showQuickSearch = true }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(sheetUp)
            Button("New Terminal Tab") { model.newLocalTab() }
                .keyboardShortcut("t", modifiers: .command)
            // One wording for every kind (6.1): "New … Tab".
            Button("New SSH Tab…") { model.openQuickConnect(.ssh) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(sheetUp)
            // The ＋ menu's order (`NewItemMenu.entries`): one list, read the same everywhere.
            if serialOn { Button("New Serial Tab…") { model.openQuickConnect(.serial) }.disabled(sheetUp) }
            if jumpOn { Button("New Jump Server…") { model.openAddHost(jumpServer: true) }.disabled(sheetUp) }
            if telnetOn { Button("New Telnet Tab…") { model.openQuickConnect(.telnet) }.disabled(sheetUp) }
            Divider()
            // No shortcut: ⌘T is New Terminal Tab, ⌘N is Hosts ▸ Add Host….
            Button("New Web Tab") { model.newWebTab() }
            Button("New RDP Tab…") { model.openQuickConnect(.rdp) }.disabled(sheetUp)
            Button("New VNC Tab…") { model.openQuickConnect(.vnc) }.disabled(sheetUp)
            Button("New Ping Tab") { model.openPing(inNewTab: true) }
            // Main window only — while Settings is key, ⌘⇧W must not close
            // a terminal tab in the background.
            Button("Close Tab") { model.requestCloseCurrentWorkspace() }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!mainWindowKey.isKey)
            Divider()
            Toggle("Log Sessions to File", isOn: $model.sessionLogging)
            // The logs listed in the app, linked to the folder (6.1); the
            // folder itself is a button in that window.
            Button("Logs…") { openWindow(id: LogsView.windowID) }
            Button("Search Logs…") { model.showLogSearch = true }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(sheetUp)
            Divider()
            // Two items, short names (the owner, 5.0 (60)): files ON a device
            // (Open File… — starts on the focused SSH tab's device and rides
            // its connection), files FOR devices (Serve File… → the popover,
            // which also holds the Transfer Log).
            Button("Transfer Client…") { model.showFileTransfer = true }
                .disabled(sheetUp)
            Button("Transfer Server…") { FileServerModel.shared.popoverShown = true }
            Divider()
            Button("Back Up Configuration…") { BackupManager.backUp() }
            Button("Restore Configuration…") { BackupManager.restore() }
        }

        // Hosts (6.1): everything about saved hosts in one menu, after View —
        // adding, groups, import/share, credentials and known hosts (they
        // used to be spread over File and the sidebar's ≡).
        CommandMenu("Hosts") {
            // Every item that presents a sheet is off while one is up
            // (`SheetGate`); the panels (Import Group, Export) are app-modal.
            Button("Add Host…") { model.openAddHost() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(sheetUp)
            Button("Add Hosts…") { model.showAddHosts() }
                .disabled(sheetUp)
            Button("New Group") { model.requestNewGroup() }
                .disabled(sheetUp)
            Divider()
            Menu("Import") {
                Button("Import Group…") { model.importGroupViaPanel() }
                Button("Import from Link…") { model.showImportLink() }
                    .disabled(sheetUp)
                // CSV, JSON or an OpenSSH config, looked over in Add Hosts first (6.0 (57)).
                Button("Import Hosts File…") { model.showAddHosts(importFile: true) }
                    .disabled(sheetUp)
            }
            Button("Export Hosts…") { model.exportHostsViaPanel() }
            Button("Shared Links…") { model.showSharedLinks = true }
                .disabled(sheetUp)
            Divider()
            Button("Credentials…") { model.showCredentials = true }
                .disabled(sheetUp)
            Button("Known Hosts…") { model.openKnownHosts() }
                .disabled(sheetUp)
            Divider()
            Button("Reorder Groups…") { model.showReorderGroups = true }
                .disabled(sheetUp)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy All Output") { model.copyAllOutput() }
                .disabled(!model.canCopyAllOutput)
            Toggle("Safe Multi-line Paste", isOn: $model.safePasteEnabled)
            Toggle("Danger Command Guard", isOn: $model.confirmDangerousCommands)
            // A break condition on a serial console (a boot loader's "press
            // Break now"). Greyed out everywhere else: SSH and a local shell
            // have no line to put one on.
            Button("Send Break") { model.sendBreak() }
                .keyboardShortcut("b", modifiers: [.control, .option])
                // Not from Logs / Guide / Settings: with one of those in
                // front, ⌃⌥B still put a BREAK on the console behind it —
                // on a router that can mean ROMMON (review 2026-11-11).
                .disabled(!model.canSendBreak || !mainWindowKey.isKey)
            Button("Send File via XMODEM…") { model.sendFileViaXModem() }
                .disabled(!model.canSendFileViaXModem || !mainWindowKey.isKey)
            Divider()
            // Search in the scrollback. SheepVT owns the engine and the
            // find bar itself — these items only forward the standard
            // NSTextFinder actions to the active terminal view (see
            // AppModel.sendFinderAction).
            Button("Find…") { model.showFind() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!ViewMenuLayout.findEnabled(model.searchTarget) || !mainWindowKey.isKey)
            Button("Find Next") { model.findNextMatch() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!ViewMenuLayout.findEnabled(model.searchTarget) || !mainWindowKey.isKey)
            Button("Find Previous") { model.findPreviousMatch() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!ViewMenuLayout.findEnabled(model.searchTarget) || !mainWindowKey.isKey)
            Button("Use Selection for Find") { model.useSelectionForFind() }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!ViewMenuLayout.findEnabled(model.searchTarget) || !mainWindowKey.isKey)
        }

        // View (6.0 (12)): grouped into submenus — the order and every
        // shortcut come from `ViewMenuLayout` (harness: ViewMenuTests).
        // Shortcuts inside a submenu still fire: AppKit walks submenus for
        // key equivalents.
        CommandGroup(after: .sidebar) {
            Button {
                model.toggleSidebar()
            } label: {
                Label("Toggle Sidebar", systemImage: "sidebar.leading")
            }
            .viewShortcut(.toggleSidebar, webSelected: isWebSelected)
            // Off only when it would HIDE the sidebar with one of its own
            // sheets up (`SheetGate.sidebarMayHide`); other sheets leave it on.
            .disabled(!model.sidebarMayHide && model.sidebarShown)
            Button {
                model.showHome()
            } label: {
                Label("Home", systemImage: "house")
            }
            .viewShortcut(.home, webSelected: isWebSelected)

            Menu("Sidebar", systemImage: "sidebar.left") {
                Toggle("Show Sidebar at Launch", isOn: $sidebarAtLaunch)
                Toggle("Keep Sidebar Open", isOn: $sidebarStaysOpen)
                // The sidebar's level bars (design G), on unless set.
                Toggle("Group Colors", isOn: $groupColors)
                // The same rows as Settings ▸ Optimization ▸ Sidebar (6.0 (32)).
                Picker("Host Badges", selection: $badgeStyle) {
                    Text("Coloured").tag(HostBadgeStyle.coloured)
                    Text("Grey").tag(HostBadgeStyle.grey)
                }
                Toggle("Show Recent", isOn: $showRecents)
                Divider()
                Button {
                    model.showReorderGroups = true
                } label: {
                    Label("Reorder Groups…", systemImage: "arrow.up.arrow.down")
                }
                .disabled(sheetUp)
                Button {
                    model.showAddHosts()
                } label: {
                    Label("Add Hosts…", systemImage: "tablecells")
                }
                .disabled(sheetUp)
            }

            Menu("Terminal", systemImage: "terminal") {
                Button {
                    model.toggleHighlightCurrent()
                } label: {
                    Label("Toggle Highlighting", systemImage: "highlighter")
                }
                .viewShortcut(.toggleHighlighting, webSelected: isWebSelected)
                .disabled(!isRemoteSessionSelected)
                // Answers `--More--` with a space on every SSH/serial tab.
                // Global: it does what the user would do next, so there is
                // nothing to decide per host.
                Toggle(isOn: $model.autoPage) {
                    Label("Auto-page (--More--)", systemImage: "arrow.down.to.line")
                }
                if familiesOn {
                    Menu("Device Family", systemImage: "cpu") {
                        ForEach(Vendor.allCases) { family in
                            Toggle(family.localizedLabel, isOn: Binding(
                                get: { model.selectedTab?.highlightVendor == family },
                                set: { _ in model.setHighlightVendorCurrent(family) }
                            ))
                        }
                    }
                    .disabled(!isRemoteSessionSelected)
                }
                // ⌘K already belongs to Quick Connect, so this takes ⌘L. Only
                // the history above the screen goes — the visible screen and
                // the remote session are untouched. ⌘L has one owner at a
                // time: this item, or Web ▸ Open Location on a web tab
                // (`ViewMenuLayout.shortcut`); both go through `commandL`,
                // which does the right one for the tab in front.
                Button {
                    model.commandL()
                } label: {
                    Label("Clear Scrollback", systemImage: "eraser")
                }
                .viewShortcut(.clearScrollback, webSelected: isWebSelected)
                .disabled(!ViewMenuLayout.clearScrollbackEnabled(model.searchTarget))
                Divider()
                Menu("Theme", systemImage: "paintpalette") {
                    Toggle("Automatic", isOn: Binding(
                        get: { model.terminalTheme == TerminalPalette.automaticID },
                        set: { _ in model.terminalTheme = TerminalPalette.automaticID }
                    ))
                    Divider()
                    ForEach(Theme.terminalThemes) { theme in
                        Toggle(theme.name, isOn: Binding(
                            get: { model.terminalTheme == theme.id },
                            set: { _ in model.terminalTheme = theme.id }
                        ))
                    }
                }
                Menu("Font", systemImage: "textformat.size") {
                    Button("Bigger") { model.stepSize(1) }
                        .viewShortcut(.fontBigger, webSelected: isWebSelected)
                    Button("Smaller") { model.stepSize(-1) }
                        .viewShortcut(.fontSmaller, webSelected: isWebSelected)
                    // On a web tab these three zoom the page (Safari's), so the last one says so.
                    Button(model.selectedWebController != nil ? String(localized: "Actual Size") : String(localized: "Default Size (\(Int(Theme.defaultFontSize)) pt)")) {
                        model.stepSize(0)
                    }
                    Divider()
                    Toggle(Theme.fontFamilyLabel(Theme.systemFontFamily), isOn: Binding(
                        get: { model.terminalFontFamily == Theme.systemFontFamily },
                        set: { _ in model.terminalFontFamily = Theme.systemFontFamily }
                    ))
                    // Same grouping as the Settings picker: system | platform | bundled | other.
                    Divider()
                    fontToggles(Theme.terminalFontSections.platform)
                    if !Theme.terminalFontSections.bundled.isEmpty {
                        Divider()
                        fontToggles(Theme.terminalFontSections.bundled)
                    }
                    if !Theme.terminalFontSections.other.isEmpty {
                        Divider()
                        Menu("Other Installed") { fontToggles(Theme.terminalFontSections.other) }
                    }
                    Divider()
                    ForEach(Theme.TerminalFontWeight.allCases) { weight in
                        Toggle(weight.label, isOn: Binding(
                            get: { model.terminalFontWeight == weight },
                            set: { _ in model.terminalFontWeight = weight }
                        ))
                    }
                    Divider()
                    Toggle("Font Smoothing", isOn: Binding(
                        get: { model.terminalFontSmoothing },
                        set: { model.terminalFontSmoothing = $0 }
                    ))
                }
            }

            // Web tabs only (greyed elsewhere): ⌘R / ⌘[ / ⌘] are free in a
            // terminal app and mean the browser's thing here.
            Menu("Web", systemImage: "globe") {
                Button {
                    model.commandL()
                } label: {
                    Label("Open Location", systemImage: "link")
                }
                .viewShortcut(.openLocation, webSelected: isWebSelected)
                .disabled(!isWebSelected)
                Button {
                    model.reloadWebPage()
                } label: {
                    Label("Reload Page", systemImage: "arrow.clockwise")
                }
                .viewShortcut(.reloadPage, webSelected: isWebSelected)
                .disabled(!isWebSelected)
                Button {
                    model.webGoBack()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .viewShortcut(.back, webSelected: isWebSelected)
                .disabled(!isWebSelected)
                Button {
                    model.webGoForward()
                } label: {
                    Label("Forward", systemImage: "chevron.right")
                }
                .viewShortcut(.forward, webSelected: isWebSelected)
                .disabled(!isWebSelected)
                Divider()
                Button {
                    model.clearWebsiteData()
                } label: {
                    Label("Clear Website Data…", systemImage: "trash")
                }
            }

            Menu("AI", systemImage: "sparkles") {
                // AI Assistant off: no panel item and no ⌥⌘A at all.
                if aiPanel.enabled {
                    Toggle(isOn: Binding(get: { aiPanel.shown }, set: { _ in aiPanel.toggle() })) {
                        Label("Show AI Panel", systemImage: "sidebar.trailing")
                    }
                    .viewShortcut(.showAIPanel, webSelected: isWebSelected)
                }
                Toggle(isOn: $aiPanel.enabled) {
                    Label("AI Assistant", systemImage: "sparkles")
                }
            }

            Menu("Bottom Bar", systemImage: "rectangle.bottomthird.inset.filled") {
                Toggle(isOn: $model.showStatusBar) {
                    Label("Show Bottom Bar", systemImage: "rectangle.bottomthird.inset.filled")
                }
                Divider()
                Picker("Connection Status", selection: $model.statusConnectionStyle) {
                    Text("Wool").tag(ConnectionIndicator.wool)
                    Text("Packet").tag(ConnectionIndicator.packet)
                    Text("Sheep").tag(ConnectionIndicator.sheep)
                    Divider()
                    Text("Off").tag(ConnectionIndicator.off)
                }
                Toggle("Session Info", isOn: $model.statusShowSession)
                Toggle("Shortcut Hints", isOn: $model.statusShowHints)
                Toggle("This Mac IP", isOn: $model.statusShowIP)
                Toggle("Clock", isOn: $model.statusShowClock)
                Toggle("File Server", isOn: $model.statusShowFileServer)
                Toggle("Transfer Progress", isOn: $model.statusShowTransfers)
            }

            // Every switch that shapes the app, after the submenus that hold
            // some of them (6.0 (53)).
            Button("Optimize…") {
                SettingsView.openOnOptimization = true
                openSettings()
                NotificationCenter.default.post(name: SettingsView.showOptimization, object: nil)
            }

            Divider()
            // macOS 27 hides link addresses and the ARP table from a local
            // tab's commands; the app reads them itself (NetworkTables).
            Button {
                model.showNetworkInfo = true
            } label: {
                Label("Network Info…", systemImage: "network")
            }
            .viewShortcut(.networkInfo, webSelected: isWebSelected)
            .disabled(sheetUp)
        }

        // Saved commands (4.2 (4)). The list is the store's, in its order;
        // ⌘⇧B opens the broadcast form.
        CommandMenu("Snippets") {
            if model.snippetStore.snippets.isEmpty {
                Text("No snippets yet")
            } else {
                ForEach(model.snippetStore.snippets) { snippet in
                    // A snippet with {{variables}} asks in a sheet first.
                    Button(snippet.name) { model.sendSnippet(snippet) }
                        .disabled(!model.canSendSnippet || sheetUp)
                }
            }
            Divider()
            Button("Send Snippet…") { model.openSnippetPicker() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.snippetStore.snippets.isEmpty || !model.canSendSnippet || sheetUp)
            Button("Edit Snippets…") { model.showSnippets = true }
                .disabled(sheetUp)
            Divider()
            if broadcastOn {
                Button("Broadcast to Tabs…") { model.showBroadcast = true }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                    .disabled(sheetUp)
            }
        }

        // Per-host command history (5.0 (1)). ⌘Y: ⌃ chords belong to the
        // remote shell (⌃R reverse search, line editing), and ⇧⌘H is
        // Toggle Highlighting.
        CommandMenu("History") {
            Button("Command History…") { model.openCommandHistory() }
                .keyboardShortcut("y", modifiers: .command)
                .disabled(!model.canUseCommandHistory || sheetUp)
            Button("Clear History for This Host…") { model.clearCommandHistoryForCurrentHost() }
                .disabled(!model.canUseCommandHistory)
        }

        CommandMenu("Tabs") {
            // Split panes (4.2 (7)). ⌘W (the key monitor) closes the focused
            // pane, or the tab when it is the last one; ⌘⇧W closes the tab.
            // Main window only, like Close Tab: ⌘D behind Settings or Search
            // Logs must not start a second login to the focused device.
            Button("Split Right") { model.splitFocusedPane(.right) }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(!model.canSplitFocusedPane(.right) || !mainWindowKey.isKey)
            Button("Split Down") { model.splitFocusedPane(.down) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(!model.canSplitFocusedPane(.down) || !mainWindowKey.isKey)
            // The tab right-click's Split with, here too (the user, 6.1 (2)).
            Menu("Split with") {
                if let here = model.selectedID {
                    ForEach(model.splitCandidates(for: here), id: \.id) { other in
                        Button(other.title) { model.splitWith(workspace: other.id, into: here) }
                    }
                }
            }
            .disabled(model.selectedID.map { model.splitCandidates(for: $0).isEmpty } ?? true || !mainWindowKey.isKey)
            Button("Close Pane") { model.closeCurrentTab() }
                .disabled(model.selectedTab == nil || !mainWindowKey.isKey)
            // Also by dragging the pane's header onto the empty tab strip.
            // Plain names (6.0 (56), the user: the split menu was hard to read).
            // 6.1 (9): the focused pane's stopwatch.
            Button("Stopwatch") { if let id = model.selectedID { FloatingTools.shared.toggleStopwatch(for: id) } }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(model.selectedID == nil || !mainWindowKey.isKey)
            // Rack Fill in the middle of the window, over any tab (6.1 (9)).
            Button("Rack Fill") { FloatingTools.shared.rackFillShown.toggle() }
                .disabled(!mainWindowKey.isKey)
            Button("Move Pane to New Tab") { model.moveFocusedPaneToNewTab() }
                .disabled((model.selectedWorkspace?.paneCount ?? 1) < 2)
            Menu("Go to Pane") {
                Button("Left") { model.focusPane(.left) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Right") { model.focusPane(.right) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Up") { model.focusPane(.up) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button("Down") { model.focusPane(.down) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
            .disabled((model.selectedWorkspace?.paneCount ?? 1) < 2 || !mainWindowKey.isKey)
            Button("Maximize Pane") { model.toggleZoomFocusedPane() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled((model.selectedWorkspace?.paneCount ?? 1) < 2 || !mainWindowKey.isKey)
            Button("Equal Sizes") { model.evenOutCurrentPanes() }
                .disabled((model.selectedWorkspace?.paneCount ?? 1) < 2 || !mainWindowKey.isKey)
            Divider()
            Button("Next Tab") { model.selectAdjacentTab(offset: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(!mainWindowKey.isKey)
            Button("Previous Tab") { model.selectAdjacentTab(offset: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(!mainWindowKey.isKey)
            Divider()
            // ⌃⌘ arrows, not ⇧⌘: ⇧⌘←/→ is select-to-line-edge in every text
            // field (sidebar search, Quick Connect) and the menu would win.
            Button("Move Tab Left") { model.moveSelectedTab(right: false) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
                .disabled(!mainWindowKey.isKey)
            Button("Move Tab Right") { model.moveSelectedTab(right: true) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
                .disabled(!mainWindowKey.isKey)
            Divider()
            ForEach(1..<10, id: \.self) { number in
                Button("Tab \(number)") { model.selectTab(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
                    .disabled(!mainWindowKey.isKey)
            }
        }
    }
}

/// The app's spelling of a device family, from the string catalog.
///
/// `Vendor.label` lives in the shared Windows source (root `Package.swift`),
/// where there is no catalog and the value is used in log lines and in the AI
/// prompt as a plain English identifier — so the localization lives here, at
/// the point the user reads it.
extension Vendor {
    var localizedLabel: String {
        switch self {
        case .auto: return String(localized: "Auto (all vendors)")
        case .cisco: return String(localized: "Cisco IOS / IOS-XE / NX-OS")
        case .arubaCX: return String(localized: "Aruba CX")
        case .arubaOS: return String(localized: "ArubaOS (Controller / MM)")
        case .huawei: return String(localized: "Huawei VRP")
        case .comware: return String(localized: "H3C / HPE Comware")
        case .juniper: return String(localized: "Juniper Junos")
        case .panos: return String(localized: "Palo Alto PAN-OS")
        case .fortios: return String(localized: "Fortinet FortiOS")
        case .gaia: return String(localized: "Check Point Gaia")
        case .linux: return String(localized: "Linux / server")
        case .containers: return String(localized: "Containers / Kubernetes")
        }
    }
}

/// A View menu item's shortcut from `ViewMenuLayout` (nil = none).
private extension View {
    func viewShortcut(_ item: ViewMenuLayout.Item, webSelected: Bool) -> some View {
        keyboardShortcut(ViewMenuLayout.shortcut(item, webSelected: webSelected).map(\.swiftUI))
    }
}

private extension ViewMenuLayout.Shortcut {
    var swiftUI: KeyboardShortcut {
        let named: [String: KeyEquivalent] = ["return": .return, "left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow]
        var mods: EventModifiers = []
        if modifiers.contains(.command) { mods.insert(.command) }
        if modifiers.contains(.shift) { mods.insert(.shift) }
        if modifiers.contains(.option) { mods.insert(.option) }
        if modifiers.contains(.control) { mods.insert(.control) }
        return KeyboardShortcut(named[key] ?? KeyEquivalent(Character(key)), modifiers: mods)
    }
}

#if DEBUG
/// The sidebar with its right-click menu open over empty space — the menu's
/// items read from the real builder (`SidebarAddMenu.build`), drawn the way
/// macOS draws a menu: an open NSMenu cannot be rendered off screen.
private struct RightClickShot: View {
    private var items: [String?] {
        SidebarAddMenu.build(model: AppModel.shared, groups: AppModel.shared.store.groups, allFolded: false,
                             reorder: nil, fold: { _ in }).items.map { $0.isSeparatorItem ? nil : $0.title }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            SidebarView(store: AppModel.shared.store).frame(width: 280).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, title in
                    if let title {
                        HStack {
                            Text(title).font(.system(size: 13))
                            Spacer()
                            if title == String(localized: "Import") { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }
                        }
                        .padding(.horizontal, 10).frame(height: 24)
                        .foregroundStyle(index == 0 ? Color.white : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 5).fill(index == 0 ? Theme.accent : Color.clear))
                    } else {
                        Divider().padding(.vertical, 5).padding(.horizontal, 10)
                    }
                }
            }
            .padding(5)
            .frame(width: 200)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.22)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.ink.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
            .offset(x: 170, y: 300)
        }
    }
}

/// A menu as macOS draws it, from the app's own item list (the guide's
/// ＋ picture): the first item lit.
private struct MenuShot: View {
    let items: [String?]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, title in
                if let title {
                    Text(title).font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).frame(height: 24)
                        .foregroundStyle(index == 0 ? Color.white : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 5).fill(index == 0 ? Theme.accent : Color.clear))
                } else {
                    Divider().padding(.vertical, 5).padding(.horizontal, 10)
                }
            }
        }
        .padding(5)
        .frame(width: 230)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.22)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.ink.opacity(0.12), lineWidth: 1))
        .padding(28)
    }
}

/// A menu drawn the way macOS draws one, beside the real view it belongs to
/// (What's New 6.1 (60)): `lit` is the item under the pointer, `checked` the
/// ticked one, a title ending in "▸" has a submenu.
private struct DrawnMenu: View {
    let items: [String?]
    var lit: String? = nil
    var checked: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if let item {
                    let submenu = item.hasSuffix(" ▸")
                    let title = submenu ? String(item.dropLast(2)) : item
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                            .opacity(item == checked ? 1 : 0)
                        Text(title).font(.system(size: 13))
                        Spacer()
                        if submenu { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)) }
                    }
                    .padding(.horizontal, 8).frame(height: 24)
                    .foregroundStyle(item == lit ? Color.white : Color.primary)
                    .background(RoundedRectangle(cornerRadius: 5).fill(item == lit ? Theme.accent : Color.clear))
                } else {
                    Divider().padding(.vertical, 5).padding(.horizontal, 10)
                }
            }
        }
        .padding(5)
        .frame(width: 210)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.22)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.ink.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 18, y: 8)
    }
}

/// `SHEEPTERM_DEBUG_SHOTS`: real views, sample data, drawn into borderless
/// windows far off screen and written as PNGs (2× for crisp pictures).
@MainActor enum DebugShots {
    static func render(to dir: String) {
        let model = AppModel.shared
        // 6.1 (60): SHEEPTERM_SHOTS_SEED=1 fills an EMPTY scratch store with
        // the sample hosts the What's New pictures show.
        if ProcessInfo.processInfo.environment["SHEEPTERM_SHOTS_SEED"] == "1" { seedSamples(model.store) }
        sampleWorkspaces(model.store.groups)
        let credentials = model.credentialStore.credentials
        // A sample saved preset for the Optimization shot (the shots build's
        // own defaults domain — never the user's).
        // SHEEPTERM_SHOTS_LONG=1: four 20-character sets, to check the row fits.
        if ProcessInfo.processInfo.environment["SHEEPTERM_SHOTS_LONG"] == "1" {
            let sets = (1...4).map { i -> OptimizationPlan.SavedPreset in
                var s = OptimizationPlan.Settings(); s.statusShowClock = i % 2 == 0; s.features[.broadcast] = i < 3
                return OptimizationPlan.SavedPreset(name: "Customer Site North\(i)", settings: s)
            }
            UserDefaults.standard.set(OptimizationPlan.encodeSaved(sets), forKey: OptimizationPlan.savedPresetsKey)
        } else if OptimizationPlan.loadSaved(UserDefaults.standard.data(forKey: OptimizationPlan.savedPresetsKey)).count != 1 {
            var lab = OptimizationPlan.Settings()
            lab.showSearchButton = false
            lab.features[.telnet] = false
            UserDefaults.standard.set(OptimizationPlan.encodeSaved([OptimizationPlan.SavedPreset(name: "Lab", settings: lab)]),
                                      forKey: OptimizationPlan.savedPresetsKey)
        }
        // Shown as "Minimal, edited" (Save / Restore Default beside it).
        UserDefaults.standard.set("role:network", forKey: "optimizationBase")
        var shots: [(String, AnyView, CGSize)] = [
            ("home", AnyView(HomeView()), CGSize(width: 1000, height: 620)),
            ("addhost", AnyView(AddHostSheet(kind: .ssh)), CGSize(width: 460, height: 640)),
            ("optimization", AnyView(OptimizationSettingsView()), CGSize(width: 700, height: 900)),
            ("credentials", AnyView(CredentialsSheet()), CGSize(width: 560, height: 360)),
            ("rightclick", AnyView(RightClickShot()), CGSize(width: 420, height: 560)),
        ]
        // The guide (Help ▸ SheepTerm Guide): its own pictures, and a few pages.
        shots.append(("newmenu", AnyView(MenuShot(items: NewItemMenu.entries(model: model).map { $0?.title })), CGSize(width: 286, height: 400)))
        shots.append(("addhosts", AnyView(AddHostsSheet(request: AddHostsRequest(groupID: nil))), CGSize(width: 780, height: 520)))
        shots.append(("logs", AnyView(LogsView()), CGSize(width: 560, height: 420)))
        for topic in ["connect", "jump", "keys"] {
            shots.append(("guide-\(topic)", AnyView(ManualView(topic: topic)), CGSize(width: 920, height: 680)))
        }
        for page in 0..<WhatsNewPlan.everything.pageCount {
            // Two digits: the files sort in page order (Help's whole set).
            shots.append((String(format: "whatsnew-%02d", page + 1), AnyView(WhatsNewView(page: page)), CGSize(width: 600, height: 600)))
        }
        // 6.1 (64): the window as an upgrade sees it — SHEEPTERM_SHOTS_WHATSNEW_FROM
        // is the release the Mac last ran (default the last public one) —
        // and a one-page window.
        let from = ProcessInfo.processInfo.environment["SHEEPTERM_SHOTS_WHATSNEW_FROM"] ?? WhatsNewPlan.lastShipped
        let upgrade = WhatsNewPlan.selection(lastRun: from, seen: nil, running: WhatsNewPlan.release, usedBefore: true)
        for page in 0..<upgrade.pageCount {
            shots.append((String(format: "whatsnew-from-%@-%02d", from, page + 1), AnyView(WhatsNewView(selection: upgrade, page: page)),
                          CGSize(width: 600, height: 600)))
        }
        shots.append(("whatsnew-one-page", AnyView(WhatsNewView(selection: WhatsNewPlan.Selection(pages: ["banner"], tips: []))),
                      CGSize(width: 600, height: 600)))
        if let bastion = model.store.groups.flatMap(\.hosts).first(where: { $0.isJumpServer == true }) {
            shots.append(("jumphost", AnyView(HostEditSheet(host: bastion)), CGSize(width: 460, height: 640)))
        }
        if model.store.groups.count > 1 {
            shots.append(("groupicon", AnyView(GroupIconSheet(group: model.store.groups[1])), CGSize(width: 340, height: 300)))
        }
        if let keyed = credentials.first(where: { $0.certificate != nil }) {
            shots.append(("credential-edit", AnyView(CredentialEditSheet(edit: CredentialEdit(credential: keyed)) {}),
                          CGSize(width: 420, height: 420)))
        }
        // What's New 6.1 (60): Workspaces, Recently Deleted, Save Split, Import.
        let plan = WorkspacePlan.load(UserDefaults.standard.data(forKey: WorkspacePlan.storageKey))
        let workspaceMenu = DrawnMenu(items: plan.workspaces.map(\.name) + [String(localized: "All Workspaces"), nil,
                                                                          String(localized: "Manage Workspaces…")],
                                      lit: plan.workspaces.dropFirst().first?.name, checked: plan.workspaces.first?.name)
        shots.append(("workspaces", AnyView(ZStack(alignment: .topLeading) {
            SidebarView(store: model.store).frame(width: 250, height: 420)
            workspaceMenu.offset(x: 14, y: 84)
        }.frame(width: 300, height: 420, alignment: .topLeading)), CGSize(width: 300, height: 420)))
        if !model.store.trash.isEmpty {
            shots.append(("recently-deleted", AnyView(RecentlyDeletedSheet(store: model.store)), CGSize(width: 460, height: 400)))
        }
        // A tab of several panes, right-clicked (TabStripView's order for an
        // SSH tab), beside the sidebar that holds its saved row.
        let tabMenu = DrawnMenu(items: [String(localized: "Split with") + " ▸", String(localized: "Save Split…"), nil,
                                        String(localized: "Reconnect"), String(localized: "Duplicate"), String(localized: "Open File"),
                                        String(localized: "Ping"), nil, String(localized: "Copy All Output"), nil,
                                        String(localized: "Stopwatch"), nil, String(localized: "New Tab") + " ▸", nil,
                                        String(localized: "Close Tab")],
                                lit: String(localized: "Save Split…"))
        shots.append(("save-split", AnyView(HStack(alignment: .top, spacing: 36) {
            SidebarView(store: model.store).frame(width: 250, height: 420)
            tabMenu.padding(.top, 24)
        }.frame(width: 540, height: 420, alignment: .topLeading)), CGSize(width: 540, height: 420)))
        // Add Hosts ▸ Import… of a PuTTY export, through the real import path.
        let sessions = URL(fileURLWithPath: dir).appendingPathComponent("Sessions.reg")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? Self.samplePuTTY.write(to: sessions, atomically: true, encoding: .utf8)
        shots.append(("import", AnyView(AddHostsSheet(request: AddHostsRequest(groupID: nil, debugImport: sessions))),
                      CGSize(width: 780, height: 520)))
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // What's New 6.1 (64), Login banners: a real terminal fed a sample
        // banner the way SSHTerminalController.printBanner prints one
        // (LoginBanner.lines), then the device's own first lines. A Metal
        // layer is not in cacheDisplay's picture: the view's own snapshot.
        let banner = SessionTerminalHost(safePaste: false)
        let bannerWindow = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 524, height: 220),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        bannerWindow.appearance = Theme.renderAppearance
        bannerWindow.contentView = banner.terminalView
        bannerWindow.orderFront(nil)
        let sampleBanner = """
        **************************************************************
        *  Authorized access only.                                   *
        *  Activity on this device is monitored and logged.          *
        *  Disconnect now if you are not an authorized user.         *
        **************************************************************
        """
        banner.terminalView.feed("\r\n\u{1b}[0m" + LoginBanner.lines(sampleBanner).joined(separator: "\r\n") + "\r\n")
        banner.terminalView.feed("\r\nLast login: Tue Nov 17 09:41:02 2026 from 10.20.0.50\r\n\r\nCX-Core-01# ")
        var windows: [NSWindow] = [bannerWindow]
        var hosts: [(String, NSView)] = []
        // A sheet is shot at its own height (no blank band above and below);
        // a page (Home, Settings) at the size given.
        let fitted: Set<String> = ["addhost", "credential-edit", "credentials", "groupicon", "jumphost", "newmenu", "addhosts",
                                   "recently-deleted", "import"]
        for (name, view, given) in shots {
            let content = view.environmentObject(model)
            let host: NSView
            var size = given
            if fitted.contains(name) {
                let sheet = NSHostingView(rootView: AnyView(content.fixedSize(horizontal: false, vertical: true)
                    .frame(width: given.width).background(Theme.chrome)))
                size = CGSize(width: given.width, height: ceil(sheet.fittingSize.height))
                host = sheet
            } else {
                host = NSHostingView(rootView: AnyView(content.frame(width: size.width, height: size.height).background(Theme.chrome)))
            }
            host.appearance = Theme.renderAppearance
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: size.width, height: size.height),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = Theme.renderAppearance
            window.contentView = host
            window.orderFront(nil)
            windows.append(window)
            hosts.append((name, host))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            for (name, host) in hosts {
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            }
            // The terminal's own picture on a margin of its background, the
            // way a tab shows it (the view draws edge to edge).
            if let data = banner.terminalView.snapshotPNG(), let image = NSBitmapImageRep(data: data)?.cgImage,
               let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: image.width + 56, height: image.height + 40, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                // The margin = one of the view's own background pixels, through
                // the same drawing path (a colour read back drifts a shade).
                if let pixel = image.cropping(to: CGRect(x: image.width - 4, y: image.height - 4, width: 1, height: 1)) {
                    ctx.interpolationQuality = .none
                    ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
                }
                ctx.draw(image, in: CGRect(x: 28, y: 20, width: image.width, height: image.height))
                if let framed = ctx.makeImage() {
                    try? NSBitmapImageRep(cgImage: framed).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: dir).appendingPathComponent("login-banner.png"))
                }
            }
            windows.forEach { $0.orderOut(nil) }
            FileManager.default.createFile(atPath: dir + "/done", contents: nil)
        }
    }

    /// Sample hosts only (192.0.2.x / 10.x, made-up names), and only into an
    /// empty store of a memory-keychain run — never a real hosts.json. Two
    /// real deletions fill Recently Deleted; Core pair is a saved split.
    private static func seedSamples(_ store: HostStore) {
        guard PasswordVault.usesMemoryKeychain, store.groups.isEmpty else { return }
        func ssh(_ name: String, _ address: String, _ user: String = "admin", badge: SSHBadge? = nil) -> Host {
            var host = Host(name: name, kind: .ssh, address: address, port: 22)
            host.username = user
            host.sshBadge = badge
            return host
        }
        func pane(_ host: Host) -> SavedSplit.Node {
            .pane(SavedSplit.Pane(hostID: host.id, kind: "ssh", name: host.name, address: host.address, port: 22, username: host.username))
        }
        var bastion = ssh("Bastion-01", "192.0.2.10", "jump")
        bastion.isJumpServer = true
        let core = ssh("CX-Core-01", "10.20.0.1"), edge = ssh("FG-Edge-01", "10.20.0.254"), retired = ssh("FG-Edge-old", "10.20.0.253")
        var pair = Host(name: "Core pair", kind: .split, address: "", port: 0)
        pair.split = SavedSplit(root: .split(vertical: false, children: [pane(core), pane(edge)], fractions: [0.5, 0.5]))
        let head = HostGroup(name: "Head Office", hosts: [core, edge, bastion, ssh("web-01", "10.30.5.21", "deploy", badge: .server), retired, pair])
        let floor = HostGroup(name: "Floor 2", hosts: [ssh("AS-F2-01", "10.20.2.11"), ssh("AS-F2-02", "10.20.2.12")], parentID: head.id)
        let dc = HostGroup(name: "Data Center", hosts: [ssh("NX-Spine-01", "10.40.0.1"), ssh("NX-Leaf-01", "10.40.0.11"), ssh("NX-Leaf-02", "10.40.0.12")])
        let lab = HostGroup(name: "Lab", hosts: [ssh("lab-sw-01", "10.99.0.1"), ssh("lab-fw-01", "10.99.0.254")])
        let branches = HostGroup(name: "Branch Sites", hosts: [ssh("BR-North-01", "10.51.0.1"), ssh("BR-South-01", "10.52.0.1")])
        let old = HostGroup(name: "Old Lab", hosts: [ssh("old-sw-01", "10.98.0.1"), ssh("old-sw-02", "10.98.0.2"), ssh("old-fw-01", "10.98.0.254")])
        store.noteExplicitUserMutation()
        store.groups = [head, floor, dc, lab, branches, old]
        store.setIcon(.building, color: .blue, forGroup: head.id)
        store.setIcon(.rack, color: .orange, forGroup: dc.id)
        store.setIcon(.lab, color: .violet, forGroup: lab.id)
        store.setIcon(.flag, color: .teal, forGroup: branches.id)
        store.setReaches([dc.id], for: bastion.id)
        store.save()
        store.removeHost(retired)
        if let group = store.groups.first(where: { $0.id == old.id }) { store.deleteGroup(group) }
    }

    /// General (Head Office, Data Center), Lab, Branches — in the argument
    /// domain only, so nothing is written to any defaults file.
    private static func sampleWorkspaces(_ groups: [HostGroup]) {
        let lab = HostWorkspace(id: UUID(uuidString: "00000000-0000-4000-8000-00000000AB01")!, name: "Lab")
        let branches = HostWorkspace(id: UUID(uuidString: "00000000-0000-4000-8000-00000000AB02")!, name: "Branches")
        var membership: [String: String] = [:]
        for group in groups where group.parentID == nil {
            if group.name == "Lab" { membership[group.id.uuidString] = lab.id.uuidString }
            if group.name == "Branch Sites" { membership[group.id.uuidString] = branches.id.uuidString }
        }
        let plan = WorkspacePlan(workspaces: [HostWorkspace(id: WorkspacePlan.defaultID, name: WorkspacePlan.defaultName), lab, branches],
                                 rootMembership: membership)
        var volatile = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        volatile[WorkspacePlan.storageKey] = WorkspacePlan.save(plan)
        volatile[WorkspacePlan.selectionKey] = WorkspacePlan.defaultID.uuidString
        UserDefaults.standard.setVolatileDomain(volatile, forName: UserDefaults.argumentDomain)
    }

    /// A PuTTY .reg export (HKCU\\Software\\SimonTatham\\PuTTY\\Sessions), sample hosts.
    static let samplePuTTY = """
    Windows Registry Editor Version 5.00

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Default%20Settings]
    "Protocol"="ssh"

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Core%20Switch]
    "HostName"="10.60.0.1"
    "PortNumber"=dword:00000016
    "UserName"="admin"
    "Protocol"="ssh"

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Edge%20Firewall]
    "HostName"="10.60.0.254"
    "PortNumber"=dword:00000016
    "UserName"="admin"
    "Protocol"="ssh"

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Build%20Server]
    "HostName"="192.0.2.40"
    "PortNumber"=dword:00000016
    "UserName"="deploy"
    "Protocol"="ssh"

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Console%20Server]
    "HostName"="10.60.0.50"
    "PortNumber"=dword:00000017
    "Protocol"="telnet"

    [HKEY_CURRENT_USER\\Software\\SimonTatham\\PuTTY\\Sessions\\Access%20Floor%203]
    "HostName"="10.60.3.11"
    "PortNumber"=dword:00000016
    "UserName"="admin"
    "Protocol"="ssh"

    """
}
#endif
