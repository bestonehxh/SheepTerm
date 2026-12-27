import AppKit
import Combine
import CryptoKit
import SheepWeb
import SwiftUI
import WebKit

/// A web tab (ConnectionKind.web): a WKWebView under a slim bar, living in a
/// pane like a terminal does (`PaneContent` — reparented, never recreated).
/// The rules it applies are pure and harness-tested in WebTabs.swift
/// (`WebAddress`, `WebTrust`, `WebFillLogin`); ARCHITECTURE.md "Web tabs".
///
/// - Cookies/sessions persist in `WKWebsiteDataStore.default()` (View →
///   Clear Website Data… empties it).
/// - One `WKScriptMessageHandler` (`sheepLogin`), and only in the app's own
///   content world (`loginWorld`): the page's scripts can neither see nor
///   call it. It carries the login field's box (the key) and what the user
///   typed into a login form (Save login) — never anything to run.
/// - Never a session log, never highlight/snippets/broadcast/history.
@MainActor
final class WebTabController: NSObject {
    /// The host this tab was opened for. `address` is the saved URL — the
    /// origin Fill Login and the stored certificate belong to.
    private(set) var host: Host
    let view: WebTabView
    let webView: SheepWebView

    var onTitleChange: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    /// The keyboard went into this tab (page, bar, card).
    var onFocus: (() -> Void)?
    /// First page that finished loading (recents).
    var onFirstLoad: (() -> Void)?
    /// Context menu → Open Link in New Tab: a web tab right after this one.
    var onOpenInNewTab: ((URL) -> Void)?
    /// The site's icon (`WebFavicon`), nil = the globe.
    var onFavicon: ((NSImage?) -> Void)?
    private var faviconSite: String?

    private var observations: [NSKeyValueObservation] = []
    private var didFirstLoad = false
    private var closed = false

    /// "Connect Once" answers in this tab: server (host + port) AND
    /// certificate. (WebKit's network session also remembers an accepted
    /// trust for that host:port for the rest of this app run.)
    private var acceptedOnce = Set<WebTrust.OnceKey>()
    /// Servers refused in the current main-frame navigation (no card cascade).
    private var refusals = WebTrust.Refusals()
    /// Page dialogs: rate-limited per tab, shown as sheets on this window.
    private var dialogGate = WebDialogGate()
    private weak var dialogSheet: NSWindow?
    /// Downloads in flight: the temporary file each one writes and where it goes.
    /// The URL of the document on screen (set at commit).
    private var committedURL: String?
    private var downloads: [ObjectIdentifier: (download: WKDownload, temporary: URL?, destination: URL?)] = [:]
    /// One certificate card at a time; other challenges wait their turn and
    /// are decided again afterwards (the answer may cover them).
    private var cardBusy = false
    private var cardWaiters: [CheckedContinuation<Void, Never>] = []
    private var cardAnswer: CheckedContinuation<ConnectionPromptReply, Never>?
    private var card: ConnectionCardView?
    private var overlay: ConnectionOverlayView?

    // MARK: error page (5.0 (53), `WebErrorPage`)

    /// The error page's own load: its commit is not a page of the site.
    /// Matched by identity, so a cancelled error page never marks the next real page as one.
    private var errorNavigation: WKNavigation?
    /// The address the error page on screen stands in for (nil while a real page shows):
    /// Reload / Return load it again instead of the stand-in.
    private(set) var errorPageURL: URL?
    /// History entries that are error pages (Back onto one is still one).
    private var errorItems: [WKBackForwardListItem] = []
    /// Web content process crashes: a page that kills it on every load is not reloaded forever.
    private var crashes: [Date] = []
    /// An error page is on screen or on its way.
    var showsErrorPage: Bool { errorPageURL != nil || errorNavigation != nil }
    /// Written into every error page this app run makes (`WebErrorPage.html(marker:)`): Back onto an error
    /// page's history entry that WebKit loads afresh (not from its cache) is the REAL page — it lacks this.
    private static let errorMarker = UUID().uuidString
    /// The page committed at an error page's history entry and is not yet known to be ours (`errorMarker`).
    private var errorUnverified = false
    /// The web process died while this tab was hidden: it reloads when shown (never on its own off screen).
    private var reloadWhenShown = false

    // MARK: login key + Save login (5.0 (23))

    /// The app's own JavaScript world: `WebLoginKey.script` and its handler
    /// live here, out of the page's reach.
    static let loginWorld = WKContentWorld.world(name: "SheepTermLogin")
    private let loginProxy = WebLoginMessageProxy()
    /// A login form the user sent, until the page says whether it went
    /// through. The password lives only here (memory) and in the question.
    private var pendingLogin: (origin: String, username: String, password: String)?
    private var loginCheckGeneration = 0
    /// Not Now was answered for these origins in this tab.
    private var declinedSaveOrigins = Set<String>()
    /// The login last put in from the key's menu, as a hash (equality is all
    /// it is for — no second plaintext copy): sending exactly that is not a
    /// new login to offer.
    private var filledFromKey: SHA256.Digest?
    /// Every login put in from the key in this tab (hashes): such a login is
    /// never linked to a site silently — picking one from Other Logins must
    /// not make it this site's login because the page posted the form twice.
    private var keyFills = Set<SHA256.Digest>()
    /// The key's field as the page last reported it (CSS px): re-placed on
    /// every layout of the tab and whenever the saved logins change.
    private var keyBoxes: [(x: Double, y: Double, w: Double, h: Double)] = []
    private var credentialsWatch: AnyCancellable?
    /// When the pending login was sent: it is given up after a minute.
    private var pendingSince = Date.distantPast
    /// A two-step sign-in's first step: the user name the user sent, for the
    /// password step that shows none (`WebLoginKey.userForSave`). Memory only.
    private var stepUser: (site: String, user: String, at: Double)?
    /// What is typed in this tab, for the certificate card that comes up in the middle of it: a Return meant for the page must
    /// not say No, with the password behind it in the address field.
    private var typed: ConnectionCardPlan.Rest?
    private var keyMonitor: Any?
    private var menuPastes: AnyCancellable?

    private static func digest(_ username: String, _ password: String) -> SHA256.Digest {
        SHA256.hash(data: Data((username + "\u{0}" + password).utf8))
    }

    /// The URL the page is on (or the saved one before anything loaded).
    var currentURL: String { webView.url?.absoluteString ?? host.address }

    /// A New Web Tab with nothing typed yet: no page at all.
    var isEmpty: Bool { webView.url == nil && host.address.isEmpty }

    /// "Save as Host…": what the Add Host form starts with (nil = nothing to save).
    var saveAsHostPrefill: (name: String, url: String)? {
        Host.saveAsHostPrefill(pageURL: webView.url?.absoluteString, title: showsErrorPage ? nil : webView.title)
    }

    init(host: Host) {
        self.host = host
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Safari's tail on WebKit's user agent (5.0 (25)): device admin pages
        // that sniff for Safari serve it the code Safari gets.
        configuration.applicationNameForUserAgent = WebUserAgent.applicationName(
            safariVersion: Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String)
        configuration.userContentController.addUserScript(
            WKUserScript(source: WebLoginKey.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                         in: Self.loginWorld))
        configuration.userContentController.add(loginProxy, contentWorld: Self.loginWorld, name: "sheepLogin")
        webView = SheepWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 480), configuration: configuration)
        view = WebTabView(webView: webView)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // Pinch to zoom, as in Safari.
        webView.allowsMagnification = true
        webView.onOpenLinkInNewTab = { [weak self] url in self?.onOpenInNewTab?(url) }
        webView.onMagnifyEnd = { [weak self] in self?.placeKeys() }
        // Smart zoom: `magnification` still reads 100 % here (WebKit asks the
        // page for the zoom target first, then animates) — hide at once, then
        // look again until the zoom has landed (review 5.0 (25) round 3).
        webView.onSmartZoom = { [weak self] in
            guard let self else { return }
            self.view.showKeys(at: [])
            for delay in WebLoginKey.smartZoomChecks {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.placeKeys() }
            }
        }
        webView.onFocus = { [weak self] in self?.onFocus?() }
        webView.isHidden = host.address.isEmpty
        view.bar.controller = self
        loginProxy.controller = self
        view.onKey = { [weak self] button in self?.showLoginMenu(from: button) }
        view.onLayout = { [weak self] in self?.placeKeys() }
        view.onWindow = { [weak self] in
            guard let self, !self.closed, self.reloadWhenShown, self.view.window != nil else { return }
            self.recoverAfterCrash()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if let self, card == nil, let window = view.window, event.window === window, let to = window.firstResponder as? NSView, to.isDescendant(of: view) {
                typed = ConnectionCardView.typed(typed, event)
            }
            return event
        }
        // Paste chosen in the menu, or in the page's own menu: typing as well, as ⌘V is.
        menuPastes = NotificationCenter.default.publisher(for: NSMenu.didSendActionNotification).sink { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.card == nil, let item = note.userInfo?["MenuItem"] as? NSMenuItem,
                      item.action == #selector(NSText.paste(_:)) || item.identifier?.rawValue == "WKMenuItemIdentifierPaste",
                      let to = self.view.window?.firstResponder as? NSView, to.isDescendant(of: self.view), self.view.window?.isKeyWindow == true else { return }
                self.typed = .init(at: ProcessInfo.processInfo.systemUptime, isReturn: false)
            }
        }
        credentialsWatch = AppModel.shared.credentialStore.$credentials
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.placeKeys() } }
        observations = [
            webView.observe(\.title) { [weak self] _, _ in MainActor.assumeIsolated { self?.titleChanged() } },
            webView.observe(\.url) { [weak self] _, _ in MainActor.assumeIsolated { self?.urlChanged() } },
            webView.observe(\.isLoading) { [weak self] _, _ in MainActor.assumeIsolated { self?.view.bar.refresh() } },
            webView.observe(\.canGoBack) { [weak self] _, _ in MainActor.assumeIsolated { self?.view.bar.refresh() } },
            webView.observe(\.canGoForward) { [weak self] _, _ in MainActor.assumeIsolated { self?.view.bar.refresh() } },
        ]
    }

    func start() {
        // New Web Tab: nothing to load — the bar, its URL field (focused by
        // the pane: `keyView`) and the chrome behind an empty page.
        if host.address.isEmpty {
            onStatus?("new tab")
            view.bar.refresh()
            return
        }
        guard let url = URL(string: host.address), WebAddress.isLoadable(url) else {
            onStatus?("failed — not an http(s) address")
            return
        }
        onStatus?("loading \(WebAddress.displayHost(of: host.address))…")
        webView.load(URLRequest(url: url))
        view.bar.refresh()
    }

    /// The tab is closing: stop, answer any waiting question, let go.
    func close() {
        closed = true
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        menuPastes = nil
        view.bar.hideSuggestions()
        settleCard(.cancel)
        // A page dialog still up: end it (its handler answers Cancel).
        if let sheet = dialogSheet, let parent = sheet.sheetParent { parent.endSheet(sheet, returnCode: .abort) }
        dialogSheet = nil
        // Downloads in flight stop; their temporary files go, the files they
        // would have replaced stay.
        for entry in downloads.values {
            entry.download.cancel { _ in }
            if let temporary = entry.temporary { WebDownloadPath.discard(temporary: temporary) }
        }
        downloads.removeAll()
        for waiter in cardWaiters { waiter.resume() }
        cardWaiters.removeAll()
        observations.removeAll()
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "sheepLogin", contentWorld: Self.loginWorld)
        loginProxy.controller = nil
        pendingLogin = nil
        stepUser = nil
        filledFromKey = nil
        keyFills.removeAll()
        keyBoxes = []
        credentialsWatch = nil
        view.showKeys(at: [])
        view.bar.hidePrompt()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        view.bar.controller = nil
    }

    private func urlChanged() {
        // An empty tab shows the chrome, not WebKit's white page.
        let hadKeyboard = (view.window?.firstResponder as? NSView)?.isDescendant(of: webView) == true
        webView.isHidden = webView.url == nil
        // Hidden, it would leave the keyboard with nobody: a No to the certificate, and the next card would not get it.
        if webView.isHidden, hadKeyboard { view.window?.makeFirstResponder(keyView) }
        view.bar.refresh()
    }

    private func titleChanged() {
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        onTitleChange?(String((title.isEmpty ? host.name : title).prefix(256)))
        // The title can land after didFinish (measured: the first page's
        // recent was written with the bare address): rename the recent once
        // it is known, and only when the name actually changes.
        let entry = recentEntry
        // The error page's title ("Can’t Connect to the Server") never names a recent.
        if didFirstLoad, !showsErrorPage, WebRecentRename.shouldRename(notedName: notedRecentName, alreadyRenamed: recentRenamed,
                                                      newName: entry.name, pageURL: webView.url?.absoluteString,
                                                      recentAddress: entry.address) {
            recentRenamed = true
            onRecentRename?()
        }
    }

    /// The name the Recent entry was last written with (nil = not yet).
    var notedRecentName: String?
    /// The one rename has happened (`WebRecentRename`).
    private var recentRenamed = false
    /// The recent's name changed (`Host.recentEntry`): write it again.
    var onRecentRename: (() -> Void)?

    // MARK: - favicon (5.0 (53))

    /// Asks the page for its icon (`WebFavicon`): drawn by the page, same origin only,
    /// once per site per 10 minutes.
    private func fetchFavicon() {
        guard let page = webView.url, let site = WebLoginKey.siteKey(page.absoluteString), site == faviconSite,
              WebFavicon.shouldAsk(site) else { return }
        let generation = WebFavicon.generation
        webView.callAsyncJavaScript(WebFaviconRules.linksScript, arguments: [:], in: nil, in: Self.loginWorld) { [weak self] result in
            guard let self, !self.closed, self.faviconSite == site else { return }
            var links: [(href: String, sizes: String)] = []
            if case .success(let value) = result, let rows = value as? [[String]] {
                links = rows.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
            }
            let urls = WebFaviconRules.candidates(links: links, page: page)
            self.webView.callAsyncJavaScript(WebFaviconRules.pageScript, arguments: ["urls": urls], in: nil, in: Self.loginWorld) { [weak self] result in
                guard let self, !self.closed, self.faviconSite == site,
                      case .success(let value as String) = result, let png = WebFaviconRules.png(fromDataURL: value),
                      let image = WebFavicon.store(site: site, png: png, generation: generation) else { return }
                self.onFavicon?(image)
            }
        }
    }

    // MARK: - bar actions

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func go(to item: WKBackForwardListItem) { webView.go(to: item) }
    /// The history list that way, nearest page first (WebKit's backList is oldest first).
    func history(back: Bool) -> [WKBackForwardListItem] {
        back ? webView.backForwardList.backList.reversed() : webView.backForwardList.forwardList
    }

    // MARK: - zoom (5.0 (25))

    private static let zoomKey = "webZoomBySite"
    static var zoomTable: [String: Double] {
        (UserDefaults.standard.dictionary(forKey: zoomKey) as? [String: Double]) ?? [:]
    }

    /// View → Bigger / Smaller / Default Size on a web tab: one Safari step,
    /// remembered for this site (`delta` 0 = 100 %).
    func zoom(_ delta: Int) {
        let next = delta == 0 ? 1 : WebZoom.step(from: Double(webView.pageZoom), by: delta)
        webView.pageZoom = next
        webView.magnification = 1
        // The page reports its field in CSS px only when THAT changes: the key moves with the zoom here.
        placeKeys()
        guard let site = committedURL.flatMap(WebLoginKey.siteKey) else { return }
        UserDefaults.standard.set(WebZoom.remember(next, for: site, in: Self.zoomTable), forKey: Self.zoomKey)
    }
    func reloadOrStop() {
        if webView.isLoading { webView.stopLoading() } else { reload() }
    }
    /// On an error page: a fresh load of the address it stands in for (reloading
    /// would only show the stand-in again). `errorPageURL` stays until a real page
    /// commits, so a stopped retry can be retried again.
    func reload() {
        if let failed = errorPageURL { webView.load(URLRequest(url: failed)) } else { webView.reload() }
    }

    /// The URL field's Return: only http/https, normalised like the form.
    /// The URL field's Return: an address loads, anything else is a Google
    /// search (`WebAddress.classifyTyped`). A saved host's tab just
    /// navigates — its saved address is never rewritten by what is typed.
    func load(typed text: String) {
        let target: String
        switch WebAddress.classifyTyped(text) {
        case .empty: return
        case .invalid(let problem):
            view.bar.notice(problem.localizedMessage)
            return
        case .url(let url), .search(let url): target = url
        }
        guard let url = URL(string: target) else { return }
        // The user goes somewhere else: a login sent before is not this page's.
        pendingLogin = nil
        // An unsaved tab follows what is typed (`Host.adoptingTypedURL`):
        // its recent, title and any Trust & Connect are about this site.
        if savedHost == nil {
            host = host.adoptingTypedURL(target)
            if (webView.title ?? "").isEmpty { onTitleChange?(host.name) }
        }
        webView.load(URLRequest(url: url))
        view.window?.makeFirstResponder(webView)
    }


    func focusLocation() { view.bar.focusLocation() }
    func showFind() { view.bar.showFind() }
    func findNext(backwards: Bool) { view.bar.find(backwards: backwards) }

    func openInDefaultBrowser() {
        guard let url = webView.url ?? URL(string: host.address), WebAddress.isLoadable(url) else { NSSound.beep(); return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Fill Login

    /// The saved host this tab is: by id, or by connection (a tab opened from
    /// Recents has a fresh id). Read live, so an edit to the saved host
    /// (login, trusted certificate) reaches an open tab.
    private var savedHost: Host? {
        Host.savedHost(for: host, in: AppModel.shared.store.groups.flatMap(\.hosts))
    }

    /// What Fill Login and the certificate check use: the saved host as it is
    /// NOW, else this tab's own (unsaved) host.
    private var liveHost: Host { savedHost ?? host }
    /// What a tab opened from this one inherits on the same origin (`Host.webTab`).
    var hostForNewTabs: Host { liveHost }

    // MARK: - login key (5.0 (23))

    /// From `WebLoginKey.script` (main frame, the app's world only).
    func loginMessage(_ message: WKScriptMessage) {
        guard !closed, message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let kind = body["k"] as? String else { return }
        switch kind {
        case "fields":
            // The key's field (one box, or none): placed now and again on
            // every layout (`placeKeys`).
            let boxes = (body["boxes"] as? [[String: Any]]) ?? []
            keyBoxes = boxes.compactMap { box in
                guard let x = box["x"] as? Double, let y = box["y"] as? Double,
                      let w = box["w"] as? Double, let h = box["h"] as? Double else { return nil }
                return (x, y, w, h)
            }
            placeKeys()
        case "user":
            guard let user = body["user"] as? String, !user.isEmpty, user.count <= 256,
                  let origin = committedURL, WebAddress.sameOrigin(origin, webView.url?.absoluteString ?? ""),
                  let site = WebLoginKey.siteKey(origin) else { return }
            stepUser = (site, user, ProcessInfo.processInfo.systemUptime)
        case "submit":
            guard let password = body["pass"] as? String, !password.isEmpty,
                  let origin = committedURL, WebAddress.sameOrigin(origin, webView.url?.absoluteString ?? "") else { return }
            let user = WebLoginKey.userForSave(typed: body["user"] as? String ?? "", step: stepUser,
                                               site: WebLoginKey.siteKey(origin), now: ProcessInfo.processInfo.systemUptime)
            pendingLogin = (origin, user, password)
            pendingSince = Date()
            loginCheckGeneration &+= 1
            let generation = loginCheckGeneration
            // A full page load is checked at didFinish too; a single-page app
            // (Aruba CX) never navigates, so look again a moment later.
            // 8 s for the last look: a busy device's login check is slow.
            for (delay, last) in [(1.5, false), (4.0, false), (8.0, true)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.checkLogin(generation: generation, last: last)
                }
            }
        default:
            break
        }
    }

    /// The key over its field, from the last box the page reported and the
    /// web view's frame NOW (a pane resize moves the page without moving the
    /// field's CSS box); none without saved logins.
    private var keyGate = WebLoginKey.KeyResizeGate()
    private var keyReplace: DispatchWorkItem?

    private func placeKeys() {
        guard !closed, WebLoginKey.showsKey(savedLogins: AppModel.shared.credentialStore.credentials.count) else {
            view.showKeys(at: [])
            return
        }
        // The page is changing width: no key until it has settled (`KeyResizeGate`).
        guard keyGate.mayPlace(width: Double(webView.frame.width - webView.obscuredContentInsets.left),
                               height: Double(webView.frame.height)) else {
            view.showKeys(at: [])
            keyReplace?.cancel()
            let again = DispatchWorkItem { [weak self] in self?.placeKeys() }
            keyReplace = again
            DispatchQueue.main.asyncAfter(deadline: .now() + WebLoginKey.KeyResizeGate.settle, execute: again)
            return
        }
        // Pinched in: the visible part of the page is shifted by the pinch
        // centre, which the key's placement does not know — no key until 100 %.
        guard WebLoginKey.keysShown(magnification: Double(webView.magnification)) else {
            view.showKeys(at: [])
            return
        }
        let zoom = Double(webView.pageZoom)
        // The page's own coordinates start right of the strip the sidebar
        // covers (`obscuredContentInsets`, `SidebarCover`).
        let covered = webView.obscuredContentInsets.left
        let web = CGRect(x: webView.frame.minX + covered, y: webView.frame.minY,
                         width: webView.frame.width - covered, height: webView.frame.height)
        view.showKeys(at: keyBoxes.compactMap { box in
            WebLoginKey.keyFrame(field: box, zoom: zoom, web: (web.minX, web.minY, web.width, web.height))
                .map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
        })
    }

    /// The key's menu: this page's logins first (the saved host's own, then
    /// every credential that lists this site); every other one behind
    /// "Other Logins" — a slip of the mouse cannot put a lab password into
    /// some other page.
    private func showLoginMenu(from button: NSView) {
        let menu = NSMenu()
        let (site, others) = WebLoginKey.menu(hostCredential: liveHost.credentialID, hostAddress: liveHost.address,
                                              page: committedURL, all: loginsForMenu)
        for login in site {
            let item = NSMenuItem(title: login.title, action: #selector(pickLogin(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = login.id
            menu.addItem(item)
        }
        if !others.isEmpty {
            let sub = NSMenu()
            for login in others {
                let item = NSMenuItem(title: login.title, action: #selector(pickLogin(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = login.id
                sub.addItem(item)
            }
            let holder = NSMenuItem(title: String(localized: "Other Logins"), action: nil, keyEquivalent: "")
            holder.submenu = sub
            menu.addItem(holder)
        }
        guard !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 2), in: button)
    }

    @objc private func pickLogin(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID,
              let credential = AppModel.shared.credentialStore.credential(for: id) else { return }
        let page = committedURL ?? ""
        let login = WebLoginKey.Login(id: credential.id, name: credential.name, username: credential.username,
                                      websites: credential.websites ?? [])
        let siteLogin = WebLoginKey.isSiteLogin(login, page: page, hostCredential: liveHost.credentialID,
                                                hostAddress: liveHost.address)
        // The saved host's own login goes into the host's own address only
        // (or a site it lists) — never into a page the tab wandered off to.
        if credential.id == liveHost.credentialID, !siteLogin {
            view.bar.notice(WebFillLogin.Refusal.otherOrigin.localizedMessage)
            NSSound.beep()
            return
        }
        fill(credential, siteLogin: siteLogin)
    }

    private var loginsForMenu: [WebLoginKey.Login] {
        AppModel.shared.credentialStore.credentials.map {
            WebLoginKey.Login(id: $0.id, name: $0.name, username: $0.username, websites: $0.websites ?? [])
        }
    }

    /// Puts `credential` into the page — never submitted. The host's own
    /// login only on the host's own address; another one (picked by the
    /// user) into the page on screen, never into a page still being replaced.
    /// `siteLogin`: the page's own login (the saved host's credential on its
    /// address, or one that lists this site) — checked against that address;
    /// any other picked login goes into the committed page on screen.
    private func fill(_ credential: Credential, siteLogin: Bool) {
        let password = AppModel.shared.credentialStore.password(for: credential) ?? ""
        let pageURL = webView.url?.absoluteString
        let page = committedURL ?? ""
        let target = siteLogin && credential.id == liveHost.credentialID && WebAddress.sameOrigin(page, liveHost.address)
            ? liveHost.address : page
        if let refusal = WebFillLogin.check(pageURL: pageURL, savedURL: target, username: credential.username,
                                            hasPassword: !password.isEmpty,
                                            provisional: WebFillLogin.isProvisional(currentURL: pageURL, committedURL: committedURL)) {
            view.bar.notice(refusal.localizedMessage)
            NSSound.beep()
            return
        }
        // The document itself is checked too (`expected`): `webView.url` can
        // name a page that is not the one on screen yet.
        guard let expected = WebFillLogin.expectedOrigin(savedURL: target) else {
            view.bar.notice(WebFillLogin.Refusal.otherOrigin.localizedMessage)
            return
        }
        filledFromKey = Self.digest(credential.username, password)
        keyFills.insert(filledFromKey!)
        webView.callAsyncJavaScript(WebFillLogin.script,
                                    arguments: ["user": credential.username, "pass": password, "expected": expected],
                                    // The page script's world (5.0 (53)): the page cannot see the
                                    // arguments, and the script's focus report stays quiet meanwhile.
                                    in: nil, in: Self.loginWorld) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let value as String) where value == "other-origin":
                self.view.bar.notice(WebFillLogin.Refusal.otherOrigin.localizedMessage)
                NSSound.beep()
            case .success(let value as String) where value == "filled" || value == "user-only":
                break
            case .success:
                self.view.bar.notice(String(localized: "No login form on this page"))
            case .failure:
                self.view.bar.notice(String(localized: "Could not fill this page"))
            }
        }
    }

    /// After a login form was sent: no password field on the page any more =
    /// it went through → offer to save it. Still one, on a page that has
    /// finished loading, at the last look = it did not. A slow device UI
    /// still loading at the last look is left to didFinish; after a minute
    /// the login is given up whatever happens.
    private func checkLogin(generation: Int, last: Bool) {
        guard !closed, generation == loginCheckGeneration, pendingLogin != nil else { return }
        if Date().timeIntervalSince(pendingSince) > 60 { pendingLogin = nil; return }
        webView.callAsyncJavaScript("return window.__sheepLoginCheck ? window.__sheepLoginCheck() : null",
                                    arguments: [:], in: nil, in: Self.loginWorld) { [weak self] result in
            guard let self, generation == self.loginCheckGeneration, let pending = self.pendingLogin else { return }
            if case .success(let value as Bool) = result, WebLoginKey.loggedIn(passwordFieldVisible: value) {
                self.pendingLogin = nil
                self.offerSave(pending)
            } else if last, !self.webView.isLoading {
                // Still the login form — or no answer at all (the script is
                // gone: a download, a non-HTML page): it did not go through.
                self.pendingLogin = nil
            }
        }
    }

    private func offerSave(_ login: (origin: String, username: String, password: String)) {
        let typed = Self.digest(login.username, login.password)
        defer { filledFromKey = nil }
        if filledFromKey == typed { return }
        let store = AppModel.shared.credentialStore
        let saved = savedHost.flatMap { WebAddress.sameOrigin($0.address, login.origin) ? $0 : nil }
        let hostCredential = saved?.credentialID.flatMap { store.credential(for: $0) }
        let originKey = WebAddress.origin(of: login.origin).map { "\($0.scheme)://\($0.host):\($0.port)" } ?? login.origin
        // Compared without a Keychain prompt: a hand-typed login must not be
        // what makes the vault ask for access.
        // Already saved = some credential holds this user and password — or
        // holds this user with a password not readable without a prompt
        // (right after an update): never risk a duplicate on a guess.
        let alreadySaved = store.credentials.contains {
            guard $0.username == login.username else { return false }
            guard let saved = Keychain.passwordWithoutPrompt(for: $0.id) else { return true }
            return saved == login.password
        }
        // The same login is saved already: this site joins its list, so the
        // key offers it here first next time (Safari's "for this website").
        if !keyFills.contains(typed), let same = store.credentials.first(where: {
            $0.username == login.username && Keychain.passwordWithoutPrompt(for: $0.id) == login.password
        }) {
            store.addWebsite(login.origin, to: same.id)
        }
        let offer = WebLoginKey.offer(username: login.username, password: login.password,
                                      hostLogin: hostCredential.map { ($0.id, $0.username, Keychain.passwordWithoutPrompt(for: $0.id)) },
                                      alreadySaved: alreadySaved,
                                      declined: declinedSaveOrigins.contains(originKey))
        let place = saved?.name ?? WebAddress.displayHost(of: login.origin)
        switch offer {
        case .none:
            return
        case .save:
            view.bar.ask(String(localized: "Save login for \(place)?"), action: String(localized: "Save")) { [weak self] yes in
                guard let self else { return }
                guard yes else { self.declinedSaveOrigins.insert(originKey); return }
                let credential = store.add(name: place, username: login.username, password: login.password,
                                           websites: WebLoginKey.siteKey(login.origin).map { [$0] } ?? [])
                // A saved host with no login of its own gets this one.
                if var host = self.savedHost, WebAddress.sameOrigin(host.address, login.origin),
                   store.credential(for: host.credentialID) == nil {
                    host.credentialID = credential.id
                    AppModel.shared.store.updateHost(host)
                }
                self.view.bar.notice(String(localized: "Login saved"))
            }
        case .update(let id):
            view.bar.ask(String(localized: "Update the password for \(login.username)?"), action: String(localized: "Update")) { [weak self] yes in
                guard let self else { return }
                guard yes else { self.declinedSaveOrigins.insert(originKey); return }
                if Keychain.setPassword(login.password, for: id) {
                    // Sessions that logged in with the old one must not reuse it.
                    AppModel.shared.forgetCachedPasswords(forCredential: id)
                    store.addWebsite(login.origin, to: id)
                    self.view.bar.notice(String(localized: "Password updated"))
                } else {
                    self.view.bar.notice(String(localized: "The password could not be saved"))
                    NSSound.beep()
                }
            }
        }
    }

    // MARK: - certificate card

    /// Waits for the card to be free, then asks. Every challenge that waited
    /// is decided again by its caller once it gets its turn.
    private func waitForCardTurn() async {
        while cardBusy && !closed {
            await withCheckedContinuation { cardWaiters.append($0) }
        }
    }

    private func releaseCardTurn() {
        cardBusy = false
        if !cardWaiters.isEmpty { cardWaiters.removeFirst().resume() }
    }

    private func ask(_ question: WebCertificateQuestion) async -> ConnectionPromptReply {
        await withCheckedContinuation { continuation in
            cardAnswer = continuation
            showCard(question)
        }
    }

    func showCard(_ question: WebCertificateQuestion) {
        let header = ConnectionCardHeader(title: host.name, subtitle: question.server)
        let card = ConnectionCardView(header: header)
        card.model.webTrack = true
        card.refused = typed
        card.onFocus = { [weak self] in self?.onFocus?() }
        let overlay = ConnectionOverlayView(frame: view.bounds)
        overlay.card = card
        overlay.onGeometryChange = { [weak card, weak overlay] in if let card, let overlay { card.sit(in: overlay) } }
        view.addSubview(overlay)
        card.sit(in: overlay)
        self.card = card
        self.overlay = overlay
        card.show(stage: .hostKey, page: .certificate(question)) { [weak self] action in
            switch action {
            case .answer(let reply): self?.settleCard(reply)
            default: self?.settleCard(.cancel)
            }
        }
        // The keyboard only if this tab already had it (the SSH card's rule).
        if let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: view) {
            card.takeKeyboard()
        }
    }

    private func settleCard(_ reply: ConnectionPromptReply) {
        let hadKeyboard = card?.hasKeyboard ?? false, rest = card?.halfTyped
        overlay?.onGeometryChange = nil
        card?.removeFromSuperview()
        overlay?.removeFromSuperview()
        card = nil
        overlay = nil
        if hadKeyboard, let window = view.window {
            window.makeFirstResponder(keyView)
            // A login typed without looking said No with its first Return: the password must not go into the address, nor to its suggestions.
            if let rest {
                StrayKeys(rest) { [weak self] window in
                    guard let self, card == nil, view.window === window else { return false }
                    return window.firstResponder === window || (window.firstResponder as? NSView)?.isDescendant(of: view) == true
                }
            }
        }
        if let answer = cardAnswer {
            cardAnswer = nil
            answer.resume(returning: reply)
        }
    }

    var hasCard: Bool { card != nil }
    var cardHasKeyboard: Bool { card?.hasKeyboard ?? false }
    @discardableResult func focusCard() -> Bool { card?.takeKeyboard() ?? false }

    /// Whether `server` is the saved host's own (scheme-less: host + port).
    private func isSavedServer(host challengeHost: String, port: Int) -> Bool {
        // ServerKey: punycode on both sides — an IDN saved host (`ไทย.th`)
        // and its challenge (`xn--o3cw4h.th`) are the same server.
        guard let saved = WebAddress.serverKey(of: liveHost.address) else { return false }
        return WebAddress.ServerKey(host: challengeHost, port: port) == saved
    }

    /// The server the main frame is going to: the URL of the main-frame
    /// navigation being decided / redirected, else the committed page, else
    /// the host's own address. Only its challenges may show the card.
    private var mainTargetURL: String?
    private var mainFrameURL: String? { mainTargetURL ?? committedURL ?? (liveHost.address.isEmpty ? nil : liveHost.address) }
    /// Untrusted subresource servers blocked in the current navigation (the
    /// bar says so once, naming the first).
    private var blockedThisNavigation = 0

    /// The Recent entry for this tab's first page (`Host.recentEntry`).
    var recentEntry: Host {
        liveHost.recentEntry(pageTitle: webView.title, isSaved: AppModel.shared.savedHost(id: liveHost.id) != nil)
    }

    /// The trust answer was "Trust & Connect": the hash goes on the host —
    /// the saved one in hosts.json when this tab is a saved host's.
    private func storeTrust(_ hash: String) {
        host.webTrustedCertSHA256 = hash
        let model = AppModel.shared
        if var saved = savedHost {
            saved.webTrustedCertSHA256 = hash
            model.store.updateHost(saved)
        }
    }

    fileprivate func decideServerTrust(_ challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        let systemTrusted = await Self.evaluate(trust)
        if systemTrusted { return (.performDefaultHandling, nil) }
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let hash = WebTrust.hex(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        let space = challenge.protectionSpace
        // Browsers never ask about a subresource: only the main frame's own
        // server gets the card; any other untrusted server is cut quietly.
        if WebTrust.action(systemTrusted: false, isMainTarget: WebTrust.isMainTarget(host: space.host, port: space.port,
                                                                                    mainURL: mainFrameURL),
                           leafSHA256: hash, stored: nil, acceptedOnce: acceptedOnce,
                           host: space.host, port: space.port) == .block {
            blockedThisNavigation += 1
            if blockedThisNavigation == 1 {
                let server = space.port == 443 ? space.host : "\(space.host):\(space.port)"
                view.bar.notice(String(localized: "Some page content was blocked (untrusted certificate: \(server))"))
            }
            return (.cancelAuthenticationChallenge, nil)
        }
        let own = isSavedServer(host: space.host, port: space.port)
        while true {
            if closed { return (.cancelAuthenticationChallenge, nil) }
            // Refused already in this navigation: no second card.
            if refusals.isRefused(host: space.host, port: space.port) { return (.cancelAuthenticationChallenge, nil) }
            let decision = WebTrust.decide(systemTrusted: false, leafSHA256: hash,
                                           stored: own ? liveHost.webTrustedCertSHA256 : nil, acceptedOnce: acceptedOnce,
                                           host: space.host, port: space.port)
            if decision == .accept { return (.useCredential, URLCredential(trust: trust)) }
            if cardBusy {
                await waitForCardTurn()
                continue
            }
            cardBusy = true
            let server = space.port == 443 ? space.host : "\(space.host):\(space.port)"
            onStatus?("certificate — \(server)")
            let reply = await ask(WebCertificateQuestion(server: server, fingerprint: hash,
                                                         changed: decision == .askChanged, canTrust: own))
            releaseCardTurn()
            switch reply {
            case .trust where own:
                storeTrust(hash)
                acceptedOnce.insert(WebTrust.OnceKey(host: space.host, port: space.port, hash: hash))
                return (.useCredential, URLCredential(trust: trust))
            case .trustOnce:
                acceptedOnce.insert(WebTrust.OnceKey(host: space.host, port: space.port, hash: hash))
                return (.useCredential, URLCredential(trust: trust))
            default:
                refusals.refuse(host: space.host, port: space.port)
                onStatus?("cancelled — certificate not trusted")
                view.bar.notice(String(localized: "Certificate not trusted — nothing loaded"))
                return (.cancelAuthenticationChallenge, nil)
            }
        }
    }

    /// The system's verdict, off the main thread (revocation checks may go
    /// to the network).
    private static func evaluate(_ trust: SecTrust) async -> Bool {
        nonisolated(unsafe) let trust = trust
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue.global(qos: .userInitiated)
            queue.async {
                let ok = SecTrustEvaluateAsyncWithError(trust, queue) { _, trusted, _ in
                    continuation.resume(returning: trusted)
                }
                if ok != errSecSuccess { continuation.resume(returning: false) }
            }
        }
    }
}

// MARK: - PaneContent

extension WebTabController: PaneContent {
    var paneView: NSView { view }
    /// The card, else the page — or the URL field while no page is shown
    /// (an empty tab, or a first load that failed).
    var keyView: NSView { card ?? (webView.url == nil ? view.bar.locationField : webView) }
    var hasPrompt: Bool { hasCard }
    var promptHasKeyboard: Bool { cardHasKeyboard }
    func focusPrompt() -> Bool { focusCard() }
    func paneDidHide() { view.bar.hideFind(); view.bar.hideSuggestions() }
    func setPointerNeedsFocus(_ needsFocus: Bool) {}
    func refreshFocusAppearance() {}
}

// MARK: - WKNavigationDelegate

extension WebTabController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return await decideServerTrust(challenge)
        }
        return (.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        if navigationAction.shouldPerformDownload { return (.download, preferences) }
        // The main frame stays on http/https (about:blank aside); a link to
        // mailto:, ssh:, file: … is refused, not handed to another app.
        // Subframes: also about:, blob:, data: — nothing that hands off to
        // another app or reads local files (`WebFramePolicy`).
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        // The error page's Return: load the real address again. Anything else
        // asking for it (a subframe, another page) gets nothing.
        if navigationAction.request.url?.scheme?.lowercased() == WebErrorPage.retryScheme {
            if isMain, errorPageURL != nil { DispatchQueue.main.async { [weak self] in self?.reload() } }
            return (.cancel, preferences)
        }
        // A link clicked, Back/Forward or Reload is not where a login lands
        // (a form post, or the page's own script, is): a login sent before
        // and not settled is dropped — never offered on the next page.
        guard WebFramePolicy.allows(navigationAction.request.url, mainFrame: isMain) else {
            if isMain { view.bar.notice(String(localized: "Only http:// and https:// open in a web tab")) }
            return (.cancel, preferences)
        }
        // A link to a fragment of the same page (a Bootstrap `<a href="#"
        // role="button">` login) is not leaving it.
        if isMain, pendingLogin != nil,
           [.backForward, .reload].contains(navigationAction.navigationType)
            || (navigationAction.navigationType == .linkActivated
                && !WebLoginKey.sameDocument(navigationAction.request.url?.absoluteString, webView.url?.absoluteString)) {
            pendingLogin = nil
        }
        if isMain { mainTargetURL = navigationAction.request.url?.absoluteString }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async
        -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, !navigationResponse.canShowMIMEType { return .download }
        if let http = navigationResponse.response as? HTTPURLResponse, navigationResponse.isForMainFrame,
           (http.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased().hasPrefix("attachment") {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        downloads[ObjectIdentifier(download)] = (download, nil, nil)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        downloads[ObjectIdentifier(download)] = (download, nil, nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // The error page's own load keeps the failure in the status (review 5.0 (53) #6).
        if navigation != nil && navigation === errorNavigation { return }
        // A new main-frame navigation: a refused certificate may be asked about again.
        refusals.newNavigation()
        blockedThisNavigation = 0
        keyBoxes = []
        view.showKeys(at: [])
        onStatus?("loading \(WebAddress.displayHost(of: currentURL))…")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // A new document: its dialogs start from zero.
        dialogGate.mainFrameNavigated()
        committedURL = webView.url?.absoluteString
        // The error page, or Back/Forward onto one (restored from the cache: still one).
        let isErrorPage = navigation != nil && navigation === errorNavigation
        let list = webView.backForwardList
        let live = list.backList + list.forwardList + [list.currentItem].compactMap { $0 }
        errorItems.removeAll { item in !live.contains { $0 === item } }
        let restoredError = !isErrorPage && list.currentItem.map { current in errorItems.contains { $0 === current } } == true
        errorPageURL = isErrorPage || restoredError ? webView.url : nil
        errorUnverified = restoredError
        if isErrorPage, let item = list.currentItem { errorItems.append(item) }
        errorNavigation = nil
        // Another site (or an error page): its own icon if one is known, else the globe.
        let site = errorPageURL == nil ? committedURL.flatMap(WebLoginKey.siteKey) : nil
        if site != faviconSite {
            faviconSite = site
            onFavicon?(WebFavicon.image(for: site))
        }
        mainTargetURL = nil
        // The zoom this site was left at (Safari remembers it per site).
        let zoom = WebZoom.zoom(for: committedURL.flatMap(WebLoginKey.siteKey), in: Self.zoomTable)
        if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom; placeKeys() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // The error page is not a page of the site: no recent, no login check,
        // and the status keeps saying what failed.
        if errorPageURL != nil {
            guard errorUnverified else { return }
            // Back onto an error page's entry: ours only if it carries this run's marker.
            errorUnverified = false
            let item = webView.backForwardList.currentItem
            webView.callAsyncJavaScript("return document.querySelector('meta[name=\"sheep-error\"]')?.content === m",
                                        arguments: ["m": Self.errorMarker], in: nil, in: Self.loginWorld) { [weak self] result in
                guard let self, !self.closed, self.webView.backForwardList.currentItem === item else { return }
                if case .success(let ours as Bool) = result, ours { return }
                self.errorPageURL = nil
                self.errorItems.removeAll { $0 === item }
                self.finishedRealPage()
            }
            return
        }
        finishedRealPage()
    }

    /// A real page finished loading (not the error page).
    private func finishedRealPage() {
        onStatus?("web · \(WebAddress.displayHost(of: currentURL))")
        // A real page restored where an error page was: its icon too.
        let site = committedURL.flatMap(WebLoginKey.siteKey)
        if site != faviconSite {
            faviconSite = site
            onFavicon?(WebFavicon.image(for: site))
        }
        fetchFavicon()
        if !didFirstLoad {
            didFirstLoad = true
            onFirstLoad?()
        }
        // A login form sent a moment ago and a new page is in: did it go through?
        if pendingLogin != nil {
            let generation = loginCheckGeneration
            checkLogin(generation: generation, last: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.checkLogin(generation: generation, last: true)
            }
        }
#if DEBUG
        // Screenshot runs only: SHEEPTERM_DEBUG_LOGIN_KEY=focus puts the caret
        // in the page's password field (the key appears); =save also raises
        // Save login's question for a sample login.
        if let mode = ProcessInfo.processInfo.environment["SHEEPTERM_DEBUG_LOGIN_KEY"] {
            webView.window?.makeFirstResponder(webView)
            webView.evaluateJavaScript("document.querySelector('input[type=password]')?.focus()")
            if mode == "save" { offerSave((committedURL ?? currentURL, "admin", "demo-only")) }
        }
#endif
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        // A redirect moves the main frame's target (the decidePolicy call for
        // it may not be made for a server redirect).
        if let url = webView.url?.absoluteString { mainTargetURL = url }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation != nil && navigation === errorNavigation {
            errorNavigation = nil   // the error page itself was cancelled (the user went elsewhere)
            return
        }
        let ns = error as NSError
        // The main frame could not load: the error page stands in for it, under
        // the failing address (the bar keeps showing what was asked for).
        if WebErrorPage.showsPage(for: ns), !closed,
           let failing = (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? webView.url, WebAddress.isLoadable(failing) {
            onStatus?("failed — \(ns.localizedDescription)")
            errorNavigation = webView.loadSimulatedRequest(URLRequest(url: failing),
                                                           responseHTML: WebErrorPage.html(for: ns, url: failing, marker: Self.errorMarker))
        } else {
            report(error)
        }
        // The login's own navigation failed (unreachable, certificate
        // refused): it did not go through.
        if !webView.isLoading || errorNavigation != nil { pendingLogin = nil }
        // The page on screen stayed: its key comes back.
        webView.callAsyncJavaScript("window.__sheepLoginReport && window.__sheepLoginReport()", arguments: [:],
                                    in: nil, in: Self.loginWorld) { _ in }
    }

    /// The page's process died (memory pressure or a crash): reloaded, as Safari
    /// does — but a page that keeps killing it gets the error page.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !closed else { return }
        let now = Date()
        crashes = crashes.filter { now.timeIntervalSince($0) < 60 } + [now]
        if crashes.count > 2, let failed = webView.url ?? URL(string: currentURL), WebAddress.isLoadable(failed) {
            onStatus?("failed — the page stopped; reload to try again")
            let error = NSError(domain: WebErrorPage.crashDomain, code: 1)
            errorNavigation = webView.loadSimulatedRequest(URLRequest(url: failed),
                                                           responseHTML: WebErrorPage.html(for: error, url: failed, marker: Self.errorMarker))
            return
        }
        // Off screen: nothing is loaded until the tab is shown (the app never sends on its own).
        guard view.window != nil else { reloadWhenShown = true; return }
        recoverAfterCrash()
    }

    /// Loads the page again as a plain GET of its address — never a re-sent form (a device's
    /// "apply" result page came from a POST).
    private func recoverAfterCrash() {
        reloadWhenShown = false
        if let failed = errorPageURL { webView.load(URLRequest(url: failed)); return }
        guard let url = webView.url ?? URL(string: currentURL), WebAddress.isLoadable(url) else { return }
        webView.load(URLRequest(url: url))
    }

    private func report(_ error: Error) {
        let ns = error as NSError
        // A navigation replaced by another (or turned into a download) is
        // not a failure anyone needs to read about.
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain", ns.code == 102 { return }
        onStatus?("failed — \(ns.localizedDescription)")
        view.bar.notice(ns.localizedDescription)
    }
}

// MARK: - WKUIDelegate

extension WebTabController: WKUIDelegate {
    /// window.open / target=_blank: the same tab.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Taken FIRST: a refused URL below must not leave the mark for the
        // next target=_blank (review 5.0 (25) #2).
        let newTab = (webView as? SheepWebView)?.takeOpenInNewTab() ?? false
        guard let url = navigationAction.request.url, WebAddress.isLoadable(url) else { return nil }
        // The context menu's Open Link in New Tab: its own tab. Anything else
        // a page opens (window.open, target=_blank) stays in this tab.
        if newTab {
            onOpenInNewTab?(url)
        } else {
            webView.load(navigationAction.request)
        }
        return nil
    }

    private func pageAlert(_ message: String, frame: WKFrameInfo) -> SheepAlert {
        let alert = SheepAlert()
        let origin = frame.securityOrigin.host.isEmpty ? host.name : frame.securityOrigin.host
        alert.messageText = String(localized: "“\(ConfigurationHygiene.sanitizedName(origin))” says")
        alert.informativeText = String(message.prefix(1_000))
        return alert
    }

    /// Shown as a sheet on this tab's window (never app-modal), at most
    /// `WebDialogGate.limit` per 10 s; the rest get their default answer
    /// and a bar notice. nil = answered automatically (no window, flood).
    private func presentDialog(_ alert: SheepAlert) async -> NSApplication.ModalResponse? {
        guard !closed, let window = view.window, window.attachedSheet == nil, dialogSheet == nil,
              dialogGate.allow(at: ProcessInfo.processInfo.systemUptime) else {
            if dialogGate.suppressed { view.bar.notice(String(localized: "Page dialogs blocked")) }
            return nil
        }
        let sheet = alert.window
        dialogSheet = sheet
        let response = await withCheckedContinuation { (continuation: CheckedContinuation<NSApplication.ModalResponse, Never>) in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        if dialogSheet === sheet { dialogSheet = nil }
        return closed ? nil : response
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        let alert = pageAlert(message, frame: frame)
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await presentDialog(alert)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        let alert = pageAlert(message, frame: frame)
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return await presentDialog(alert) == .alertFirstButtonReturn
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        let alert = pageAlert(prompt, frame: frame)
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: SheepAlert.contentWidth, height: 22)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return await presentDialog(alert) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// Camera / microphone: never (a device's web UI has no use for them).
    /// (The async spelling WebKit calls; the near-miss name before this was
    /// never called, so a page fell back to the default prompt.)
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        .deny
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard let window = view.window else { return panel.runModal() == .OK ? panel.urls : nil }
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }
}

// MARK: - WKDownloadDelegate

extension WebTabController: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard !closed else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let answer: NSApplication.ModalResponse
        if let window = view.window { answer = await panel.beginSheetModal(for: window) } else { answer = panel.runModal() }
        guard answer == .OK, let url = panel.url, !closed else { return nil }
        // Written beside the destination under a temporary name; the file
        // that is there now (the panel asked about replacing it) stays until
        // the download has finished.
        let temporary = WebDownloadPath.temporary(for: url)
        downloads[ObjectIdentifier(download)] = (download, temporary, url)
        return temporary
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let entry = downloads.removeValue(forKey: ObjectIdentifier(download)),
              let temporary = entry.temporary, let destination = entry.destination else { return }
        do {
            // Marked like a browser download BEFORE the rename — the mark
            // moves with it (a replace keeps the new file's), so the real
            // name never exists unmarked. Not marked is not a failure.
            Quarantine.markIfNeeded(temporary)
            try WebDownloadPath.finish(temporary: temporary, destination: destination)
            view.bar.notice(String(localized: "Download finished"))
        } catch {
            WebDownloadPath.discard(temporary: temporary)
            view.bar.notice(String(localized: "Download failed — \(error.localizedDescription)"))
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let entry = downloads.removeValue(forKey: ObjectIdentifier(download)), let temporary = entry.temporary {
            WebDownloadPath.discard(temporary: temporary)
        }
        guard !closed else { return }
        view.bar.notice(String(localized: "Download failed — \(error.localizedDescription)"))
    }
}

/// WKWebView that says when it takes the keyboard (pane focus).
final class SheepWebView: WKWebView {
    var onFocus: (() -> Void)?
    var onOpenLinkInNewTab: ((URL) -> Void)?
    /// Set by the context menu's Open Link in New Tab just before WebKit asks
    /// for a new web view (`createWebViewWith`); taken once.
    private var newTabMark = WebNewTabMark()
    private let newTabMenu = WebNewTabMenu()
    /// A pinch ended: the login keys are placed again (or stay hidden while zoomed).
    var onMagnifyEnd: (() -> Void)?
    /// A two-finger double-tap began a zoom (`smartMagnify`).
    var onSmartZoom: (() -> Void)?

    func takeOpenInNewTab() -> Bool { newTabMark.take() }

    /// WebKit's "Open Link in New Window" becomes "Open Link in New Tab"
    /// (`WebNewTabMenu`: WebKit's item, retitled, left otherwise untouched).
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        newTabMark.clear()
        newTabMenu.prepare(menu) { [weak self] in self?.newTabMark.set() }
    }

    // Every phase: the key hides as soon as the pinch leaves 100 %, and is
    // placed again when it ends back at 100 %.
    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onMagnifyEnd?()
    }

    /// Two-finger double-tap: WebKit animates `magnification` without any
    /// `magnify(with:)` (review 5.0 (25) round 2) — hide now, place again
    /// once the animation is over.
    override func smartMagnify(with event: NSEvent) {
        super.smartMagnify(with: event)
        onSmartZoom?()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?() }
        return ok
    }
}

/// The tab's view: the bar on top, the page under it, and the login key
/// over a focused login field (5.0 (23) — an app view, so the page can
/// neither see nor restyle it).
final class WebTabView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        resolvingColors { layer?.backgroundColor = NSColor(Theme.chrome).cgColor }
    }
    let bar = WebBarView()
    let webView: WKWebView
    /// The key was clicked (the controller shows the login menu at it).
    var onKey: ((NSView) -> Void)?
    /// Every layout (a pane resize moves the page under a key).
    var onLayout: (() -> Void)?
    /// The tab came into (or left) a window — shown or hidden.
    var onWindow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindow?()
    }
    /// One key per login field on screen (user, password) — created as needed.
    private var keyButtons: [NSButton] = []

    private func makeKey() -> NSButton {
        let image = NSImage(systemSymbolName: "key.fill", accessibilityDescription: String(localized: "Saved logins"))?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        let button = LoginKeyButton(image: image ?? NSImage(), target: self, action: #selector(keyClicked(_:)))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.refusesFirstResponder = true
        button.toolTip = String(localized: "Saved logins")
        addSubview(button)
        return button
    }

    /// A key at each frame; the rest hidden (an empty list hides them all).
    func showKeys(at frames: [CGRect]) {
        while keyButtons.count < frames.count { keyButtons.append(makeKey()) }
        for (index, button) in keyButtons.enumerated() {
            if index < frames.count {
                button.frame = frames[index]
                button.isHidden = false
            } else {
                button.isHidden = true
            }
        }
    }

    @objc private func keyClicked(_ sender: NSButton) { onKey?(sender) }

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: CGRect(x: 0, y: 0, width: 800, height: 480))
        wantsLayer = true
        resolvingColors { layer?.backgroundColor = NSColor(Theme.chrome).cgColor }
        // Nothing of the page draws outside the tab. WebKit paints a resize
        // a frame or two late: when the sidebar opens, the page moves right
        // and narrows at once, and for those frames the OLD, wider picture
        // sat at the new origin — its right edge spilled past the tab and
        // jumped back (the user: "ขอบเว็บทางขวากระตุก"). Clipped, the late
        // frames are cut at the tab's edge instead. (macOS 14+ views no
        // longer clip by default.)
        clipsToBounds = true
        layer?.masksToBounds = true
        addSubview(webView)
        addSubview(bar)
    }

    /// How much of the page the left sidebar covers right now (`SidebarCover`):
    /// this pane's left in the window minus its left with the sidebar closed.
    private func sidebarCover() -> CGFloat {
        guard window != nil else { return 0 }
        var view: NSView? = superview
        var leaf: PaneLeafView?
        while let current = view {
            if leaf == nil, let found = current as? PaneLeafView { leaf = found }
            if let tree = current as? PaneTreeView {
                guard let leaf, let closed = tree.closedLeft(ofSession: leaf.session) else { return 0 }
                let offset = convert(CGPoint.zero, to: leaf).x
                return CGFloat(SidebarCover.cover(paneLeft: Double(convert(CGPoint.zero, to: nil).x),
                                                  closedLeft: Double(closed + offset)))
            }
            view = current.superview
        }
        return 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: WebBarView.height)
        let height = max(0, bounds.height - WebBarView.height)
        // The page starts where it would with the sidebar closed and runs
        // under the sidebar, which WebKit is told covers it (`SidebarCover`).
        let cover = sidebarCover()
        webView.frame = CGRect(x: -cover, y: WebBarView.height, width: bounds.width + cover, height: height)
        if webView.obscuredContentInsets.left != cover {
            webView.obscuredContentInsets = NSEdgeInsets(top: 0, left: cover, bottom: 0, right: 0)
        }
        for case let overlay as ConnectionOverlayView in subviews { overlay.frame = bounds }
        onLayout?()
    }
}

/// The slim bar above the page: icon buttons (back, forward, reload/stop),
/// the URL field, Fill Login (key) and Open in Default Browser. A find field
/// appears only while ⌘F is in use; a short notice only while there is one.
final class WebBarView: NSView, NSSearchFieldDelegate {
    /// The address field's rounded back (its colours follow the appearance).
    private weak var fieldBack: NSView?

    /// Layer colours, again on every light/dark change (6.2 (10)).
    private func applyColors() {
        resolvingColors {
            layer?.backgroundColor = NSColor(Theme.chrome).cgColor
            fieldBack?.layer?.backgroundColor = NSColor(Theme.tabActive).cgColor
            fieldBack?.layer?.borderColor = NSColor(Theme.accent).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }
    static let height: CGFloat = WebBarGeometry.barHeight

    weak var controller: WebTabController?

    private let back = WebBarView.button("chevron.left", String(localized: "Back (⌘[)"), HistoryButton())
    private let forward = WebBarView.button("chevron.right", String(localized: "Forward (⌘])"), HistoryButton())
    private let reload = WebBarView.button("arrow.clockwise", String(localized: "Reload (⌘R)"), ChromeBoxButton())
    private let external = WebBarView.button("arrow.up.right.square", String(localized: "Open in Default Browser"), ChromeBoxButton())
    private let urlField = LocationField()
    /// The URL field (an empty tab's keyboard target).
    var locationField: NSView { urlField }
    private let findField = NSSearchField()
    private let noticeLabel = NSTextField(labelWithString: "")
    private var noticeGeneration = 0
    /// Save login's question (5.0 (23)): a line and two small buttons in
    /// the URL field's right end, in place of a notice — never a dialog.
    private let promptLabel = NSTextField(labelWithString: "")
    private let promptYes = NSButton(title: String(localized: "Save"), target: nil, action: nil)
    private let promptNo = NSButton(title: String(localized: "Not Now"), target: nil, action: nil)
    private var promptAnswer: ((Bool) -> Void)?
    private var promptGeneration = 0
    private var promptShown: Bool { !promptLabel.isHidden }
    private var queuedNotice: String?
    private var findShown = false

    // URL field suggestions (5.0 (53), SheepWeb's list): what is typed, saved
    // and recent web hosts, then Google's words (`WebSuggest`: never for a private address).
    private let suggestions = SuggestionPanel()
    private enum SuggestRow { case typed(String), site(name: String, url: String), search(String) }
    private var suggestRows: [SuggestRow] = []
    private var typedText = ""
    private var suggestTask: URLSessionDataTask?
    private var googleWords: [String] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for (button, action) in [(back, #selector(goBack)), (forward, #selector(goForward)), (reload, #selector(reloadOrStop)),
                                 (external, #selector(openExternal))] {
            button.target = self
            button.action = action
            addSubview(button)
        }
        // Hold (or right-click) Back / Forward: the pages that way, nearest first.
        back.historyMenu = { [weak self] in self?.historyMenu(back: true) }
        forward.historyMenu = { [weak self] in self?.historyMenu(back: false) }
        urlField.isBordered = false
        urlField.drawsBackground = false
        urlField.focusRingType = .none
        urlField.font = .systemFont(ofSize: WebBarGeometry.fontSize)
        urlField.textColor = NSColor(Theme.tabText)
        urlField.lineBreakMode = .byTruncatingTail
        urlField.cell?.isScrollable = true
        urlField.cell?.wraps = false
        urlField.placeholderString = String(localized: "Search or enter address")
        urlField.delegate = self
        urlField.onFocusChange = { [weak self] in self?.refreshFocusBorder() }
        urlField.target = self
        urlField.action = #selector(urlEntered)
        urlField.wantsLayer = true
        let fieldBack = NSView()
        fieldBack.wantsLayer = true
        fieldBack.layer?.cornerRadius = WebBarGeometry.fieldCornerRadius
        fieldBack.layer?.cornerCurve = .continuous
        fieldBack.layer?.borderWidth = 0
        fieldBack.identifier = NSUserInterfaceItemIdentifier("urlBack")
        addSubview(fieldBack)
        self.fieldBack = fieldBack
        applyColors()
        addSubview(urlField)
        findField.font = .systemFont(ofSize: 12)
        findField.controlSize = .small
        findField.placeholderString = String(localized: "Find")
        findField.sendsSearchStringImmediately = false
        findField.target = self
        findField.action = #selector(findEntered)
        findField.delegate = self
        findField.isHidden = true
        addSubview(findField)
        noticeLabel.font = .systemFont(ofSize: WebBarGeometry.noticeFontSize)
        noticeLabel.textColor = SheepAlert.cautionYellow
        noticeLabel.lineBreakMode = .byTruncatingTail
        noticeLabel.isHidden = true
        addSubview(noticeLabel)
        promptLabel.font = .systemFont(ofSize: WebBarGeometry.noticeFontSize, weight: .medium)
        promptLabel.textColor = NSColor(Theme.tabText)
        promptLabel.lineBreakMode = .byTruncatingTail
        for (button, action) in [(promptYes, #selector(promptSaid(_:))), (promptNo, #selector(promptSaid(_:)))] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11)
            button.refusesFirstResponder = true
            button.target = self
            button.action = action
            button.isHidden = true
            addSubview(button)
        }
        promptLabel.isHidden = true
        addSubview(promptLabel)
        suggestions.onPick = { [weak self] index in self?.commitSuggestion(index) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private static func button<B: NSButton>(_ symbol: String, _ help: String, _ button: B) -> B {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?
            .withSymbolConfiguration(.init(pointSize: WebBarGeometry.buttonSymbolSize, weight: .regular))
        button.image = image ?? NSImage()
        button.title = ""
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.imagePosition = .imageOnly
        button.contentTintColor = NSColor(Theme.dimText)
        // No hover tooltip (the user's rule for icon buttons); VoiceOver
        // still gets the name.
        button.setAccessibilityLabel(help)
        return button
    }

    /// 1 pt accent border while the URL field (its field editor) has the keyboard.
    /// Called when the field takes the keyboard and when its editing ends
    /// (the field editor reports that on every resign, typed or not).
    private func refreshFocusBorder() {
        let responder = window?.firstResponder
        let focused = urlField.currentEditor() != nil
            && (responder === urlField || (responder as? NSTextView)?.delegate === urlField)
        let fieldBack = subviews.first { $0.identifier?.rawValue == "urlBack" }
        fieldBack?.layer?.borderWidth = focused ? WebBarGeometry.focusBorderWidth : 0
    }

    override func layout() {
        super.layout()
        let h = Self.height
        let size = WebBarGeometry.buttonSize
        let buttonY = WebBarGeometry.centredY(size)
        for (index, button) in [back, forward, reload].enumerated() {
            button.frame = CGRect(x: WebBarGeometry.buttonX(index), y: buttonY, width: size, height: size)
        }
        var right = bounds.width - WebBarGeometry.edgeInset
        for button in [external] {
            right -= size
            button.frame = CGRect(x: right, y: buttonY, width: size, height: size)
            right -= WebBarGeometry.buttonGap
        }
        right -= WebBarGeometry.fieldGap - WebBarGeometry.buttonGap
        if findShown {
            let width: CGFloat = 170
            let findHeight = findField.intrinsicContentSize.height
            findField.frame = CGRect(x: right - width, y: (h - findHeight) / 2, width: width, height: findHeight)
            right -= width + 6
        }
        let fieldX = WebBarGeometry.fieldX
        let fieldWidth = max(40, right - fieldX)
        let fieldY = WebBarGeometry.centredY(WebBarGeometry.fieldHeight)
        let fieldBack = subviews.first { $0.identifier?.rawValue == "urlBack" }
        fieldBack?.frame = CGRect(x: fieldX, y: fieldY, width: fieldWidth, height: WebBarGeometry.fieldHeight)
        let textHeight = urlField.intrinsicContentSize.height
        // The text sits on the field's own centre line.
        let textY = (fieldY + (WebBarGeometry.fieldHeight - textHeight) / 2).rounded()
        let inset = WebBarGeometry.textInset
        if promptShown {
            promptLabel.sizeToFit()
            promptYes.sizeToFit()
            promptNo.sizeToFit()
            let buttons = promptYes.frame.width + promptNo.frame.width + 4
            let labelWidth = min(promptLabel.frame.width, max(60, fieldWidth * 0.7 - buttons - 8))
            let width = labelWidth + 8 + buttons
            var px = fieldX + fieldWidth - width - 6
            promptLabel.frame = CGRect(x: px, y: (h - promptLabel.frame.height) / 2, width: labelWidth, height: promptLabel.frame.height)
            px += labelWidth + 8
            promptNo.frame = CGRect(x: px, y: (h - promptNo.frame.height) / 2, width: promptNo.frame.width, height: promptNo.frame.height)
            px += promptNo.frame.width + 4
            promptYes.frame = CGRect(x: px, y: (h - promptYes.frame.height) / 2, width: promptYes.frame.width, height: promptYes.frame.height)
            let textWidth = WebBarGeometry.urlTextWidth(fieldWidth: fieldWidth, noticeWidth: width)
            urlField.frame = CGRect(x: fieldX + inset, y: textY, width: textWidth, height: textHeight)
            noticeLabel.frame = .zero
            return
        }
        noticeLabel.sizeToFit()
        let noticeWidth = min(noticeLabel.frame.width, fieldWidth * 0.6)
        // The URL text stops where a shown notice starts (it used to run under it).
        let textWidth = WebBarGeometry.urlTextWidth(fieldWidth: fieldWidth, noticeWidth: noticeLabel.isHidden ? nil : noticeWidth)
        urlField.frame = CGRect(x: fieldX + inset, y: textY, width: textWidth, height: textHeight)
        noticeLabel.frame = CGRect(x: fieldX + fieldWidth - noticeWidth - inset, y: (h - noticeLabel.frame.height) / 2,
                                   width: noticeWidth, height: noticeLabel.frame.height)
    }

    /// Buttons and the field follow the page.
    func refresh() {
        guard let controller else { return }
        let web = controller.webView
        back.isEnabled = web.canGoBack
        forward.isEnabled = web.canGoForward
        let symbol = web.isLoading ? "xmark" : "arrow.clockwise"
        reload.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: WebBarGeometry.buttonSymbolSize, weight: .regular))
        reload.setAccessibilityLabel(web.isLoading ? String(localized: "Stop") : String(localized: "Reload"))
        reload.isEnabled = !controller.isEmpty
        external.isEnabled = WebAddress.isLoadable(controller.webView.url ?? URL(string: controller.host.address))
        for button in [back, forward, reload, external] {
            button.contentTintColor = NSColor(button.isEnabled ? Theme.tabText : Theme.dimText).withAlphaComponent(button.isEnabled ? 0.85 : 0.4)
        }
        if urlField.currentEditor() == nil {
            urlField.stringValue = WebAddress.displayURL(controller.webView.url?.absoluteString ?? controller.host.address)
        }
    }

    /// A short line at the right of the URL field, gone after a few seconds.
    func notice(_ text: String) {
        // A question is up: it keeps the place; the notice shows after it.
        if promptShown { queuedNotice = text; return }
        noticeGeneration &+= 1
        let generation = noticeGeneration
        noticeLabel.stringValue = text
        noticeLabel.isHidden = false
        needsLayout = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.noticeGeneration == generation else { return }
            self.noticeLabel.isHidden = true
            self.needsLayout = true
        }
    }

    /// Save login's question: `answer(true)` = the action, `false` = Not Now.
    /// A newer question replaces it (unanswered); it goes by itself after a
    /// minute, unanswered — the password it holds goes with it.
    func ask(_ text: String, action: String, answer: @escaping (Bool) -> Void) {
        promptGeneration &+= 1
        let generation = promptGeneration
        promptAnswer = answer
        promptLabel.stringValue = text
        promptYes.title = action
        for view in [promptLabel, promptYes, promptNo] as [NSView] { view.isHidden = false }
        noticeLabel.isHidden = true
        needsLayout = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.promptGeneration == generation else { return }
            self.hidePrompt()
        }
    }

    func hidePrompt() {
        promptGeneration &+= 1
        promptAnswer = nil
        for view in [promptLabel, promptYes, promptNo] as [NSView] { view.isHidden = true }
        needsLayout = true
        if let text = queuedNotice {
            queuedNotice = nil
            notice(text)
        }
    }

    @objc private func promptSaid(_ sender: NSButton) {
        let answer = promptAnswer
        hidePrompt()
        answer?(sender === promptYes)
    }

    func focusLocation() {
        window?.makeFirstResponder(urlField)
        urlField.currentEditor()?.selectAll(nil)
    }

    func showFind() {
        findShown = true
        findField.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        window?.makeFirstResponder(findField)
        findField.currentEditor()?.selectAll(nil)
    }

    func hideFind() {
        guard findShown else { return }
        findShown = false
        findField.isHidden = true
        needsLayout = true
    }

    func find(backwards: Bool) {
        guard let controller else { return }
        let text = findField.stringValue
        guard !text.isEmpty else { showFind(); return }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        controller.webView.find(text, configuration: configuration) { [weak self] result in
            if !result.matchFound { self?.notice(String(localized: "Not found")) ; NSSound.beep() }
        }
    }

    @objc private func goBack() { controller?.goBack() }

    private func historyMenu(back: Bool) -> NSMenu? {
        guard let controller else { return nil }
        let items = controller.history(back: back)
        let menu = NSMenu()
        for item in items {
            let title = item.title?.isEmpty == false ? item.title! : item.url.absoluteString
            let entry = NSMenuItem(title: title, action: #selector(goToHistory(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = item
            menu.addItem(entry)
        }
        return menu
    }

    @objc private func goToHistory(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? WKBackForwardListItem else { return }
        controller?.go(to: item)
    }
    @objc private func goForward() { controller?.goForward() }
    @objc private func reloadOrStop() { controller?.reloadOrStop() }
    @objc private func openExternal() { controller?.openInDefaultBrowser() }

    @objc private func urlEntered() {
        controller?.load(typed: urlField.stringValue)
    }

    @objc private func findEntered() {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        find(backwards: shift)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        controller?.onFocus?()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if (obj.object as? NSTextField) === urlField {
            // The field editor is still first responder while this is posted.
            DispatchQueue.main.async { [weak self] in self?.refreshFocusBorder() }
            hideSuggestions()
            refresh()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === urlField else { return }
        // While an input method composes (Thai, Japanese, Chinese…) the text is not final.
        guard let editor = urlField.currentEditor() as? NSTextView, !editor.hasMarkedText() else { return }
        typedText = editor.string
        fetchGoogle()
        refreshSuggestions()
    }

    func hideSuggestions() {
        suggestTask?.cancel()
        suggestTask = nil
        googleWords = []
        suggestRows = []
        suggestions.hide()
    }

    private func fetchGoogle() {
        suggestTask?.cancel()
        let query = typedText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Saved and recent hosts' names and addresses never go to Google (customer device names).
        let store = AppModel.shared.store
        let known = (store.groups.flatMap(\.hosts) + store.recents).flatMap { host -> [String] in
            [host.name, host.kind == .web ? WebAddress.displayHost(of: host.address) : host.address]
        }
        suggestTask = WebSuggest.fetch(query, known: known) { [weak self] words in
            guard let self, self.urlField.currentEditor() != nil,
                  self.typedText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            self.googleWords = words
            // Not while the user is on a row (it would change under the selection).
            guard (self.suggestions.selectedIndex ?? 0) == 0 else { return }
            self.refreshSuggestions()
        }
        if suggestTask == nil { googleWords = [] }
    }

    private func refreshSuggestions() {
        let text = typedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let window, urlField.currentEditor() != nil else {
            suggestRows = []
            suggestions.hide()
            return
        }
        var rows: [SuggestRow] = [.typed(text)]
        let needle = text.lowercased()
        var seen = Set<String>()
        let store = AppModel.shared.store
        for host in store.groups.flatMap(\.hosts) + store.recents where host.kind == .web && !host.address.isEmpty {
            guard host.name.lowercased().contains(needle) || WebAddress.displayURL(host.address).lowercased().contains(needle),
                  seen.insert(host.address).inserted else { continue }
            rows.append(.site(name: host.name, url: host.address))
            if rows.count >= 5 { break }
        }
        rows += googleWords.filter { $0.lowercased() != needle }.prefix(max(0, 8 - rows.count)).map(SuggestRow.search)
        suggestRows = rows
        let items: [SuggestionItem] = rows.map { row in
            switch row {
            case .typed(let text):
                if case .url(let url) = WebAddress.classifyTyped(text) {
                    return SuggestionItem(symbol: "globe", image: WebFavicon.image(for: WebLoginKey.siteKey(url)),
                                          title: WebAddress.displayURL(url))
                }
                return SuggestionItem(symbol: "magnifyingglass", title: text, detail: String(localized: "Google Search"))
            case .site(let name, let url):
                return SuggestionItem(symbol: "globe", image: WebFavicon.image(for: WebLoginKey.siteKey(url)),
                                      title: name, detail: WebAddress.shortLabel(url))
            case .search(let word):
                return SuggestionItem(symbol: "magnifyingglass", title: word)
            }
        }
        guard let back = subviews.first(where: { $0.identifier?.rawValue == "urlBack" }) else { return }
        let anchor = window.convertToScreen(back.convert(back.bounds, to: nil))
        suggestions.show(items, below: anchor, width: max(back.bounds.width, 320), parent: window, select: 0)
    }

    private func commitSuggestion(_ index: Int) {
        guard index < suggestRows.count, let controller else { return }
        let row = suggestRows[index]
        hideSuggestions()
        switch row {
        case .typed(let text): controller.load(typed: text)
        case .site(_, let url): controller.load(typed: url)
        case .search(let word): controller.load(typed: WebAddress.searchURL(for: word))
        }
    }

    /// While moving through rows, the field shows the row (as Chrome).
    private func previewSuggestion() {
        guard let index = suggestions.selectedIndex, index < suggestRows.count,
              let editor = urlField.currentEditor() else { return }
        switch suggestRows[index] {
        case .typed(let text): editor.string = text
        case .site(_, let url): editor.string = WebAddress.displayURL(url)
        case .search(let word): editor.string = word
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // Held on the certificate card, it would load the refused address again as the field gets the keyboard.
        if control === urlField, selector == #selector(NSResponder.insertNewline(_:)), let e = NSApp.currentEvent, e.type == .keyDown, e.isARepeat { return true }
        if control === urlField, suggestions.isShowing {
            switch selector {
            case #selector(NSResponder.moveDown(_:)):
                suggestions.moveSelection(1); previewSuggestion(); return true
            case #selector(NSResponder.moveUp(_:)):
                suggestions.moveSelection(-1); previewSuggestion(); return true
            case #selector(NSResponder.insertNewline(_:)):
                // Row 0 is what was typed: the field's own Return loads it.
                if let index = suggestions.selectedIndex, index > 0 { commitSuggestion(index); return true }
                hideSuggestions()
                return false
            case #selector(NSResponder.cancelOperation(_:)):
                hideSuggestions(); return true
            default:
                break
            }
        }
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if control === findField {
            hideFind()
            if let web = controller?.webView { window?.makeFirstResponder(web) }
            return true
        }
        if control === urlField {
            urlField.stringValue = WebAddress.displayURL(controller?.webView.url?.absoluteString ?? controller?.host.address ?? "")
            if let controller, !controller.isEmpty { window?.makeFirstResponder(controller.webView) }
            return true
        }
        return false
    }
}

/// Hands `WebLoginKey.script`'s messages to the tab without the content
/// controller holding the tab (it retains its handlers).
final class WebLoginMessageProxy: NSObject, WKScriptMessageHandler {
    weak var controller: WebTabController?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { controller?.loginMessage(message) }
    }
}

/// The key in a login field: a white key on a solid accent pill so it
/// stands out on a white field (the user: not noticeable; size kept),
/// lighter under the pointer, darker while pressed.
final class LoginKeyButton: NSButton {
    private var hovering = false { didSet { refresh() } }
    private var pressing = false { didSet { refresh() } }
    private var area: NSTrackingArea?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let fresh = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                   owner: self, userInfo: nil)
        addTrackingArea(fresh)
        area = fresh
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        pressing = true
        super.mouseDown(with: event)
        pressing = false
    }

    private func refresh() {
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.cornerCurve = .continuous
        // Solid accent with a white key: it has to be seen on a white field.
        resolvingColors {
            let accent = NSColor(Theme.accent).usingColorSpace(.sRGB) ?? NSColor(Theme.accent)
            let fill = pressing ? accent.blended(withFraction: 0.25, of: .black) : (hovering ? accent.blended(withFraction: 0.12, of: .white) : accent)
            layer?.backgroundColor = (fill ?? accent).cgColor
        }
        contentTintColor = .white
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}

/// The web bar's URL field: tells the bar when it takes the keyboard, so the
/// focus border (`WebBarGeometry.focusBorderWidth`) can follow it.
final class LocationField: NSTextField {
    var onFocusChange: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { DispatchQueue.main.async { [weak self] in self?.onFocusChange?() } }
        return took
    }
}

/// Back / Forward in the bar: a click goes one page; holding the button (or
/// a right-click) lists the pages that way, Safari's history menu.
/// An AppKit icon button with the chrome's icon box (`ChromeIconBox`): a
/// soft rounded fill under the pointer, brighter while pressed (the user:
/// the same box on every button, the web bar's too).
class ChromeBoxButton: NSButton {
    // Back turning disabled under the pointer must drop its box at once.
    override var isEnabled: Bool { didSet { refresh() } }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
    private var hovering = false { didSet { refresh() } }
    private var pressing = false { didSet { refresh() } }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let fresh = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                   owner: self, userInfo: nil)
        addTrackingArea(fresh)
        area = fresh
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseDown(with event: NSEvent) {
        pressing = true
        super.mouseDown(with: event)
        pressing = false
    }

    /// The history buttons track the press themselves and report it here.
    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        pressing = flag
    }

    private func refresh() {
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        let alpha: CGFloat = !isEnabled ? 0 : (pressing ? 0.2 : (hovering ? 0.08 : 0))
        resolvingColors { layer?.backgroundColor = Theme.inkNS(alpha).cgColor }
        contentTintColor = pressing && isEnabled ? NSColor(Theme.tabText) : (hovering && isEnabled ? NSColor(Theme.tabText) : NSColor(Theme.dimText))
    }
}

final class HistoryButton: ChromeBoxButton {
    /// The menu for this direction (built when it is needed).
    var historyMenu: (() -> NSMenu?)?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        // Held 0.4 s without letting go: the menu instead of the click.
        // Released inside = the click; outside = cancelled (as any button).
        highlight(true)
        defer { highlight(false) }
        let deadline = Date().addingTimeInterval(0.4)
        var inside = true
        while Date() < deadline {
            guard let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged],
                                              until: Date().addingTimeInterval(0.02), inMode: .eventTracking, dequeue: true) else { continue }
            inside = bounds.contains(convert(next.locationInWindow, from: nil))
            highlight(inside)
            if next.type == .leftMouseUp {
                if inside { sendAction(action, to: target) }
                return
            }
        }
        guard inside else {
            // Held outside: wait for the release, nothing happens.
            _ = window.nextEvent(matching: [.leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true)
            return
        }
        highlight(false)
        showHistory()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        showHistory()
    }

    private func showHistory() {
        guard let menu = historyMenu?(), !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 2), in: self)
    }
}

/// `WebAddress.Problem` / `WebFillLogin.Refusal` live in the source shared with
/// the Windows build (no String Catalog there), so their lines are put into
/// words here, where the Mac shows them.
extension WebAddress.Problem {
    var localizedMessage: String {
        switch self {
        case .empty: return String(localized: "Enter a URL")
        case .whitespace: return String(localized: "URL must not contain spaces")
        case .scheme: return String(localized: "Only http:// and https:// are supported")
        case .invalid: return String(localized: "Not a valid URL")
        case .passwordInURL: return String(localized: "Put the password in a credential, not the URL")
        }
    }
}

extension WebFillLogin.Refusal {
    var localizedMessage: String {
        switch self {
        case .noLogin: return String(localized: "No saved login for this host")
        case .otherOrigin: return String(localized: "Not filled — this page is not the saved host’s address")
        case .noPage: return String(localized: "Nothing to fill yet")
        case .loading: return String(localized: "Page is still loading")
        }
    }
}
