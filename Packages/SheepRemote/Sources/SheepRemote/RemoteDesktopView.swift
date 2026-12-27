import AppKit
import IOSurface
import SheepRemoteCore
import Synchronization

/// Paints the remote picture into IOSurfaces handed to a plain layer (SheepVT's present path) and sends keys, mouse and
/// wheel back. Only the changed rectangles are copied; each surface remembers what it still misses.
@MainActor
public final class RemoteDesktopView: NSView, @preconcurrency NSTextInputClient {
    private struct Slot { let s: IOSurface; var missing: Dirty }
    private var slots: [Slot] = [], size = (0, 0), pending = false
    private let picture = CALayer()
    public var link: RemoteLink? { didSet { reset(); (link?.engine as? RDPClient)?.onPasteRefused = { DispatchQueue.main.async { NSSound.beep() } } } }
    /// Nothing of the last connection reaches the next: a paint still due (it would block every later one), a held button.
    private func reset() {
        slots = []; size = (0, 0); picture.contents = nil; film = nil; before = nil; picture.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1); picture.sublayers = nil; live = false; paused = nil; pending = false; resting?.cancel(); resting = nil; settling = nil
        last = (-1, -1); farCopy = nil; copiedThere = nil; buttons = 0; heldMods = []; controlClick = false; turnX = 0; turnY = 0; shape = nil; pointer = .arrow; scrolls = false
    }
    /// It takes a trackpad's turn as it is, not only notches.
    private var scrolls = false
    /// The desktop is up: keys and mouse go to it.
    public private(set) var live = false
    public var target = KeyPlan.Target.pc
    public var onFocus: (() -> Void)?
    public private(set) var paints = 0
    /// The surface on the layer (tests).
    var shown: IOSurface? { picture.contents as? IOSurface }
    var surfaces: Int { slots.count }
    /// The remote screen in its own pixels; 0 x 0 before the first picture.
    public var desktopSize: (width: Int, height: Int) { size }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layerContentsRedrawPolicy = .never; layer!.backgroundColor = .black; layer!.isOpaque = true; layer!.masksToBounds = true
        picture.contentsGravity = .resize; picture.isOpaque = true; picture.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer!.addSublayer(picture)
        setAccessibilityElement(true); setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { true }
    public override func becomeFirstResponder() -> Bool { onFocus?(); return true }

    /// From the link's `.ready`.
    public func start() { guard let link else { return }; target = link.engine.farEnd; scrolls = link.engine.takesScroll; live = true; pointerChanged(); applyPause(); sized() }
    /// The view has had another size for a moment, and is on screen: the far desktop may follow.
    public var onResize: (() -> Void)?
    private var sizing: DispatchWorkItem?
    private func sized() {
        sizing?.cancel(); sizing = nil; guard live else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.live, self.window != nil, !self.isHiddenOrHasHiddenAncestor, self.bounds.width >= 200, self.bounds.height >= 150 else { return }
            self.onResize?()
        }
        sizing = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }
    public override func setFrameSize(_ s: NSSize) { let was = frame.size; super.setFrameSize(s); if s != was { sized() } }
    public func stop() { live = false; resting?.cancel(); resting = nil; settling = nil; ticker?.invalidate(); ticker = nil }

    // MARK: picture

    private nonisolated let asked = Mutex(false)
    /// From the link's `.picture`, on any thread; a burst wakes main once.
    public nonisolated func pictureArrived() {
        guard asked.withLock({ a in defer { a = true }; return !a }) else { return }
        DispatchQueue.main.async { self.asked.withLock { $0 = false }; self.schedule() }
    }
    /// At once when the screen has been still, otherwise at the next frame: RDP bitmap updates have no
    /// "end of frame", and a scrolling xrdp session brings more than a thousand a second.
    private var ticker: CADisplayLink?
    private func schedule() {
        guard !pending else { return }; pending = true
        guard window != nil, !isHiddenOrHasHiddenAncestor else { return }   // no ticks there: painted when it is shown again
        if ticker == nil { ticker = displayLink(target: self, selector: #selector(tick)); ticker!.isPaused = true; ticker!.add(to: .main, forMode: .common) }
        if ticker!.isPaused { paint(); ticker!.isPaused = false }
    }
    @objc func tick() { if pending { paint() } else { ticker?.isPaused = true } }
    private func paint() {
        guard let c = link?.engine else { pending = false; return }
        if let p = link?.video?.take() { pending = false; return show(p) }
        // High Performance: what still comes as rectangles is not what is on the screen.
        if film != nil { pending = false; if c.lock.try() { _ = c.takeDirty(); c.lock.unlock() }; return }
        // Never wait for the decoder: main stays free, and the next tick tries again.
        guard c.lock.try() else { return }
        pending = false
        if settling != nil {
            switch settling!.look(clock(), c.redrawn ?? 0, black: c.fb.isBlack) {
            case .wait: pending = true; c.lock.unlock(); return
            case .old: break
            case .done: settling = nil
            }
        }
        let d = c.takeDirty(); guard !d.isEmpty else { c.lock.unlock(); return }
        let fb = c.fb
        if size != (fb.width, fb.height) { size = (fb.width, fb.height); slots = []; needsLayout = true }
        for i in slots.indices { slots[i].missing.add(d) }
        let shown = picture.contents as? IOSurface
        var i = slots.firstIndex { !$0.s.isInUse && $0.s !== shown } ?? -1
        if i < 0 {
            guard let s = IOSurface(properties: [.width: fb.width, .height: fb.height, .bytesPerElement: 4, .pixelFormat: 0x42475241 as UInt32]) else { c.lock.unlock(); return }
            IOSurfaceSetValue(s, "IOSurfaceColorSpace" as CFString, Self.colours(c.farEnd).copyPropertyList()!)
            var all = Dirty(); all.add(Rect(0, 0, fb.width, fb.height)); slots.append(Slot(s: s, missing: all)); i = slots.count - 1
        }
        let s = slots[i].s; s.lock(options: [], seed: nil)
        for r in slots[i].missing.rects {
            for y in r.y..<(r.y + r.h) { memcpy(s.baseAddress + y * s.bytesPerRow + r.x * 4, fb.px + y * fb.width + r.x, r.w * 4) }
        }
        s.unlock(options: [], seed: nil); slots[i].missing.clear(); c.lock.unlock()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if needsLayout { place() }
        picture.contents = s
        CATransaction.commit(); CATransaction.flush()
        paints += 1
    }

    /// A Mac sends its pixels as they are for its own screen, which since 2016 is a P3 one.
    nonisolated static func colours(_ t: KeyPlan.Target) -> CGColorSpace { CGColorSpace(name: t == .mac ? CGColorSpace.displayP3 : CGColorSpace.sRGB)! }

    /// macOS's own numbers for the two phases (CGScrollPhase, CGMomentumScrollPhase), which are not NSEvent's.
    nonisolated static func phase(_ p: NSEvent.Phase) -> Int { p.contains(.began) ? 1 : p.contains(.changed) ? 2 : p.contains(.ended) ? 4 : p.contains(.cancelled) ? 8 : p.contains(.mayBegin) ? 128 : 0 }
    nonisolated static func momentum(_ p: NSEvent.Phase) -> Int { p.contains(.began) ? 1 : p.contains(.changed) ? 2 : p.contains(.ended) || p.contains(.cancelled) ? 3 : 0 }

    // MARK: the pointer
    /// From the link's `.pointer`.
    /// From the link's `.pointer`, on any thread; a burst wakes main once.
    public nonisolated func pointerArrived() {
        guard askedPointer.withLock({ a in defer { a = true }; return !a }) else { return }
        DispatchQueue.main.async { self.askedPointer.withLock { $0 = false }; self.pointerTurns += 1; self.pointerChanged() }
    }
    private nonisolated let askedPointer = Mutex(false)
    /// For the tests.
    private(set) var pointerTurns = 0
    public func pointerChanged() {
        guard let c = link?.engine else { return }
        pointerReads += 1
        // Main never waits for the decoder, here either.
        guard c.lock.try() else {
            guard !pointerWaits else { return }
            pointerWaits = true; DispatchQueue.main.asyncAfter(deadline: .now() + 0.004) { [weak self] in self?.pointerWaits = false; self?.pointerChanged() }; return
        }
        let s = c.pointerShape; c.lock.unlock()
        shape = s; dress()
    }
    private var pointerWaits = false
    private(set) var pointerReads = 0
    private var shape: PointerShape?
    private(set) var pointer = NSCursor.arrow
    /// As large on the glass as the picture it belongs to.
    private var dressed = (0, 0)
    private func dress() {
        dressed = size
        pointer = Self.cursor(shape, scale: size.0 > 0 && picture.frame.width > 0 ? picture.frame.width / CGFloat(size.0) : 0.5, colours: Self.colours(target))
        window?.invalidateCursorRects(for: self)
    }
    public override func resetCursorRects() { if live { addCursorRect(picture.frame.intersection(bounds), cursor: pointer) } }
    nonisolated static func cursor(_ s: PointerShape?, scale: CGFloat, colours: CGColorSpace) -> NSCursor {
        guard let s else { return .arrow }
        guard s.width > 0, s.height > 0 else { return NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero) }
        guard let p = CGDataProvider(data: Data(s.pixels) as CFData),
              let i = CGImage(width: s.width, height: s.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: s.width * 4, space: colours,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return .arrow }
        return NSCursor(image: NSImage(cgImage: i, size: NSSize(width: CGFloat(s.width) * scale, height: CGFloat(s.height) * scale)), hotSpot: NSPoint(x: CGFloat(s.hotX) * scale, y: CGFloat(s.hotY) * scale))
    }

    // MARK: video
    /// The picture on the layer and the one before it: the window server may still be reading that one.
    private var film: VideoPicture?, before: VideoPicture?
    /// For the tests.
    private(set) var films = 0
    var shownVideo: VideoPicture? { film }
    var stripFrames: [CGRect] { picture.sublayers?.map(\.frame) ?? [] }
    /// The decoder's own surfaces go on the layer; Core Animation turns them into colours on the graphics chip.
    func show(_ p: VideoPicture) {
        before = film; film = p; films += 1; slots = []
        if size != (p.width, p.height) { size = (p.width, p.height); needsLayout = true }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if p.strips.count == 1 {
            let b = p.strips[0]; picture.sublayers = nil; picture.contents = b
            picture.contentsRect = CGRect(x: 0, y: 0, width: Double(p.width) / Double(CVPixelBufferGetWidth(b)), height: Double(p.height) / Double(CVPixelBufferGetHeight(b)))
        } else {
            picture.contents = nil; let n = p.strips.count
            if picture.sublayers?.count != n { picture.sublayers = p.strips.map { _ in let l = CALayer(); l.contentsGravity = .resize; l.isOpaque = true; return l }; needsLayout = true }
            for (l, b) in zip(picture.sublayers!, p.strips) { l.contents = b }
        }
        if needsLayout { place() }
        placeStrips()
        CATransaction.commit(); CATransaction.flush(); paints += 1
    }

    /// Every strip at its place in the picture, the last one cut where the screen ends.
    private func placeStrips() {
        guard let film, let all = picture.sublayers else { return }
        var y = 0.0; let k = picture.bounds.height / CGFloat(film.height)
        for (l, b) in zip(all, film.strips) {
            let w = Double(CVPixelBufferGetWidth(b)), h = Double(CVPixelBufferGetHeight(b)), seen = max(0, min(h, Double(film.height) - y))
            l.contentsRect = CGRect(x: 0, y: 0, width: Double(film.width) / w, height: seen / h); l.frame = CGRect(x: 0, y: y * k, width: picture.bounds.width, height: seen * k)
            l.magnificationFilter = picture.magnificationFilter; l.minificationFilter = picture.minificationFilter; y += h
        }
    }

    /// Where a `w` x `h` pixel screen goes in `bounds`: whole pixels, centred, shrunk to fit, never larger than one point
    /// a pixel (a small KVM screen stays readable without filling a 5K display with mush).
    nonisolated static func place(_ w: Int, _ h: Int, in bounds: CGSize, scale: CGFloat) -> CGRect {
        guard w > 0, h > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        var k = min(bounds.width / CGFloat(w), bounds.height / CGFloat(h), 1)
        // A screen made for this very pane (RDP) is a pixel or two off at most: keep it 1:1 and sharp.
        if abs(k * scale - 1) < 0.012 { k = 1 / scale }
        let s = CGSize(width: CGFloat(w) * k, height: CGFloat(h) * k)
        func snap(_ v: CGFloat) -> CGFloat { (v * scale).rounded(.down) / scale }
        return CGRect(x: snap((bounds.width - s.width) / 2), y: snap((bounds.height - s.height) / 2), width: s.width, height: s.height)
    }
    private func place() {
        let scale = window?.backingScaleFactor ?? 2, r = Self.place(size.0, size.1, in: bounds.size, scale: scale)
        let moved = picture.frame != r; picture.contentsScale = scale; picture.frame = r
        if moved || dressed != size { dress() }
        let whole = r.width * scale / CGFloat(max(1, size.0))
        let f: CALayerContentsFilter = abs(whole - whole.rounded()) < 0.001 ? .nearest : .linear
        picture.magnificationFilter = f; picture.minificationFilter = f == .nearest ? .nearest : .trilinear
        placeStrips()
    }
    public override func layout() { super.layout(); CATransaction.begin(); CATransaction.setDisableActions(true); place(); CATransaction.commit() }
    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true; sized() }

    // MARK: hidden tab — the far end stops sending

    /// A look at another tab is no reason to stop the far end: coming back would make it draw everything again, and that
    /// shows as a blink. After this long out of sight it does stop.
    static let restAfter = 10.0
    var restAfter = RemoteDesktopView.restAfter, clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// Tests: whether the window is on screen, and what the far end is told.
    var onScreen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }, onPause: ((Bool) -> Void)?
    private var resting: DispatchWorkItem?
    /// The far end draws its screen anew, in pieces, often black first: the old picture stays until the new one has been
    /// quiet for a moment. Only what it draws counts, not the traffic of a moving mouse.
    struct Settling {
        private var count = 0, first: Double?, dark: Double?, seen: Double?, last = 0.0
        static let quiet = 0.15, most = 1.0, mostBlack = 2.0, longest = 3.0
        enum Verdict { case old, wait, done }
        /// `n` = its pictures since it was told to go on. `.old`: none yet, what is there is from before.
        mutating func look(_ now: Double, _ n: Int, black: Bool) -> Verdict {
            if n == 0 { self = Settling(); return .old }
            if n != count { count = n; last = now }
            if first == nil { first = now }
            // It may turn black bit by bit, with our old picture in the rest: only once it is not black any more has it begun.
            if black { seen = nil; dark = dark ?? now } else { dark = nil; if seen == nil { seen = now; last = now } }
            guard now - first! < Self.longest else { return .done }
            guard let seen else { return now - dark! < Self.mostBlack ? .wait : .done }
            return now - last < Self.quiet && now - seen < Self.most ? .wait : .done
        }
    }
    private(set) var settling: Settling?
    private func rest() {
        resting?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.live, self.paused == true, let link = self.link else { return }
            self.resting = nil; self.onPause?(true); link.pause(true)
            // The picture on the layer stays, to be there at once; the other surfaces (20 MB each on a large screen) are made again when needed.
            self.slots.removeAll { [shown = self.shown] in $0.s !== shown }
        }
        resting = w; DispatchQueue.main.asyncAfter(deadline: .now() + restAfter, execute: w)
    }
    private func wake() {
        if let r = resting { r.cancel(); resting = nil; return }              // it never stopped
        if picture.contents != nil, link?.engine is RDPClient { settling = Settling() }
        onPause?(false); link?.pause(false)
    }
    private var paused: Bool?
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window { NotificationCenter.default.addObserver(self, selector: #selector(applyPause), name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        freshTicker(); applyPause()
    }
    public override func viewDidHide() { super.viewDidHide(); applyPause() }
    /// A ticker of a view that was off screen may never tick again (hidden, in no window, a minimized one).
    private func freshTicker() { ticker?.invalidate(); ticker = nil; if pending { pending = false; schedule() } }
    public override func viewDidUnhide() { super.viewDidUnhide(); freshTicker(); applyPause() }
    @objc private func applyPause() {
        guard live, link != nil else { return }
        let p = window == nil || isHiddenOrHasHiddenAncestor || !onScreen(window!)
        if p { endWord() }
        guard p != (paused ?? false) else { return }
        paused = p; if p { letGo(); rest() } else { wake(); freshTicker(); sized() }
    }

    // MARK: keys — a chord goes down and up at once: AppKit never delivers keyUp while ⌘ is held.

    private static func mods(_ f: NSEvent.ModifierFlags) -> Mods {
        var m: Mods = []
        if f.contains(.command) { m.insert(.command) }; if f.contains(.shift) { m.insert(.shift) }
        if f.contains(.option) { m.insert(.option) }; if f.contains(.control) { m.insert(.control) }
        return m
    }
    private func handle(_ e: NSEvent) -> Bool {
        guard live, link != nil else { return false }
        let m = Self.mods(e.modifierFlags)
        if m.isDisjoint(with: [.command, .option, .control]), let t = KeyPlan.text(keyCode: e.keyCode, shift: m.contains(.shift), characters: e.characters ?? "") {
            sendText(t); return true
        }
        if m.contains(.option), m.isDisjoint(with: [.command, .control]), let t = KeyPlan.optionText(e.characters ?? "") { sendText(t); return true }
        var code = e.keyCode
        if !m.isDisjoint(with: [.command, .control]) {
            code = KeyPlan.chordKey(keyCode: code, letter: KeyPlan.chordLetter(characters: e.characters, plain: e.charactersIgnoringModifiers, command: m.contains(.command)))
        }
        guard case .send(let mods, let key) = KeyPlan.verdict(keyCode: code, mods: m, target: target) else { return false }
        endWord()
        // ⌘⇧V too: the paste of a Linux terminal.
        if code == 7 || code == 8, !m.isDisjoint(with: [.command, .control]) { copying(m) }
        if m.contains(.command), code == 9 { pasteChord(mods, key) } else { press(mods, key) }
        return true
    }
    private func sendText(_ t: String) {
        guard let link else { return }
        if link.engine.textPace == 0 { link.type { $0.text(t) } } else { for u in t.unicodeScalars { link.type(text: true) { $0.text(String(u)) } } }
    }
    private nonisolated static func press(_ c: RemoteEngine, _ mods: [RemoteKey], _ key: RemoteKey?) {
        for k in mods { c.key(k, down: true) }; if let key { c.key(key, down: true); c.key(key, down: false) }; for k in mods.reversed() { c.key(k, down: false) }
    }
    private func press(_ mods: [RemoteKey], _ key: RemoteKey?) { link?.type { Self.press($0, mods, key) } }
    /// This Mac's clipboard as it was when the far end last copied: still so = the far copy, maybe a file, is the newer one.
    private var farCopy: Int?
    /// What a paste chord did, for the debug log; never the text.
    public var onPaste: ((String) -> Void)?
    /// The same at the last ⌃C or ⌃X sent there.
    private var copiedThere: Int?
    /// Tests put their own here.
    var board = NSPasteboard.general, refuse: @MainActor @Sendable () -> Void = { NSSound.beep() }
    /// The user copied over there; again after its text was put on this Mac's clipboard.
    public func farCopied() { farCopy = board.changeCount }
    /// ⌘C over there makes ⌘V paste what was copied there, even where the far end does not say so (VNC tells of text only).
    /// ⌃C also stops a program: this Mac's text still goes with the next ⌘V then.
    private func copying(_ m: Mods) { if m.contains(.command) { farCopied() } else { copiedThere = board.changeCount } }
    /// The Mac's clipboard leaves this Mac here and nowhere else: with the user's own paste.
    private func pasteChord(_ mods: [RemoteKey], _ key: RemoteKey) {
        lastKey = (ProcessInfo.processInfo.systemUptime, false)
        guard board.changeCount != farCopy else { onPaste?("the far end copied last"); return press(mods, key) }
        if link?.engine is RDPClient, let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { return pasteFiles(urls.map(\.path), mods, key) }
        guard let s = board.string(forType: .string), !s.isEmpty else {
            // A picture, a file or nothing at all: the chord would paste the text we gave it before. Not so when the
            // user copied over there since (VNC does not say so unless it was text).
            onPaste?("no text here"); let since = board.changeCount == copiedThere, refuse = self.refuse
            link?.type { c in if c.holdsOurText, !since { DispatchQueue.main.async(execute: refuse) } else { Self.press(c, mods, key) } }
            return
        }
        onPaste?("offered"); link?.type { c in if !c.offerClipboard(s, then: { Self.press(c, mods, key) }) { DispatchQueue.main.async { NSSound.beep() } } }
    }
    /// The names go too, for a program that takes text only. The walk through the folders is not main's or the link's work.
    private func pasteFiles(_ paths: [String], _ mods: [RemoteKey], _ key: RemoteKey) {
        guard let link else { return }; let refuse = self.refuse, names = board.string(forType: .string); onPaste?("files")
        link.type(after: { FileOffer.gather(paths) }) { c, offer in
            guard let offer, let c = c as? RDPClient, c.offerFiles(offer, text: names, then: { Self.press(c, mods, key) }) else { DispatchQueue.main.async(execute: refuse); return }
        }
    }
    public override func performKeyEquivalent(with e: NSEvent) -> Bool {
        window?.firstResponder === self && e.modifierFlags.contains(.command) ? handle(e) : false
    }
    /// The last key typed or text pasted over there, for the page that comes up as the desktop goes.
    public private(set) var lastKey: (time: Double, isReturn: Bool)?
    public override func keyDown(with e: NSEvent) {
        guard live else { return super.keyDown(with: e) }
        lastKey = (e.timestamp, e.keyCode == 36 || e.keyCode == 76)
        if compose(e) { return }
        if !handle(e) { super.keyDown(with: e) }
    }

    // MARK: composed text (dead keys, Chinese / Japanese / Korean) — nothing is drawn here, the input method shows its own window

    private var marked = "", markedAt = NSRange(location: 0, length: 0), committed: [String]?, opened = false, handedBack = false
    /// Tests stand in for the input method here.
    var inputMethod: ((NSEvent) -> Bool)?, deadOption: (UInt16, Bool) -> Bool = { DeadKeys.onlyWithOption($0, shift: $1) }
    /// True when the input method took the key. A repeat goes past it: held letters repeat there, no accent menu here.
    private func compose(_ e: NSEvent) -> Bool {
        let m = Self.mods(e.modifierFlags)
        guard let context = inputContext, m.isDisjoint(with: [.command, .control]) else { return false }
        let typed = e.characters ?? "", first = typed.unicodeScalars.first?.value ?? 0
        guard !marked.isEmpty || !e.isARepeat && (!m.contains(.option) || typed.isEmpty && deadOption(e.keyCode, m.contains(.shift))) && (typed.isEmpty || first > 0x20 && first != 0x7F && !(0xF700...0xF8FF).contains(first)) else { return false }
        committed = []; opened = false; handedBack = false
        let took = inputMethod?(e) ?? context.handleEvent(e), text = committed ?? []; committed = nil
        // Return, Tab or an arrow that ended a word: the word went in, the key itself is still ours to send.
        let ours = marked.isEmpty && (handedBack || !took)
        if text.isEmpty { return !ours || opened }
        if !opened, marked.isEmpty, text.allSatisfy({ $0 == typed }) { return false }          // a plain layout hands the key back
        text.forEach(sendText); return !ours
    }
    public func insertText(_ string: Any, replacementRange: NSRange) {
        marked = ""; guard let s = (string as? NSAttributedString)?.string ?? string as? String, !s.isEmpty else { return }
        if committed != nil { committed!.append(s) } else if live { sendText(s) }
    }
    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString)?.string ?? string as? String ?? ""; markedAt = selectedRange; if !marked.isEmpty { opened = true }
    }
    /// The word as it stands is the word, as in any text field.
    public func unmarkText() { let s = marked; marked = ""; insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
    /// A word still open here (the last Korean syllable always is) goes before whatever the user does next: a chord, a click, another pane.
    private func endWord() {
        guard !marked.isEmpty else { return }
        let s = marked; marked = ""; inputContext?.discardMarkedText(); marked = s; unmarkText()
    }
    public func hasMarkedText() -> Bool { !marked.isEmpty }
    public func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: (marked as NSString).length) }
    public func selectedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : markedAt }
    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    public func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    /// Where the candidates go: at the pointer's last place, for want of a caret we can see.
    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let r = picture.frame, p = NSPoint(x: r.minX + r.width * CGFloat(max(0, last.0)) / CGFloat(max(1, size.0)), y: r.minY + r.height * CGFloat(max(0, last.1)) / CGFloat(max(1, size.1)))
        return window?.convertToScreen(convert(NSRect(x: p.x, y: p.y, width: 1, height: 20), to: nil)) ?? .zero
    }
    public override func doCommand(by selector: Selector) { handedBack = true }
    public override func resignFirstResponder() -> Bool { endWord(); return true }

    /// ⌘C ⌘V ⌘X ⌘A from the Edit menu do what the keys do.
    private func edit(_ code: UInt16) {
        guard live, case .send(let mods, let key) = KeyPlan.verdict(keyCode: code, mods: .command, target: target) else { return }
        endWord()
        if code == 7 || code == 8 { copying(.command) }
        if code == 9 { pasteChord(mods, key) } else { press(mods, key) }
    }
    @objc public func copy(_ sender: Any?) { edit(8) }
    @objc public func paste(_ sender: Any?) { edit(9) }
    @objc public func cut(_ sender: Any?) { edit(7) }
    public override func selectAll(_ sender: Any?) { edit(0) }
    /// Keys a Mac keyboard has no way to type (the tab's menu).
    public func sendControlAltDelete() { endWord(); press([.control, .alt], RemoteKey(0xD3, 0xFFFF)) }
    public func sendWindowsKey() { endWord(); press([.windows], nil) }

    // MARK: mouse

    private var buttons: UInt8 = 0, heldMods: [RemoteKey] = []
    private func remote(_ e: NSEvent) -> (Int, Int)? {
        let r = picture.frame; guard live, r.width > 0 else { return nil }
        let p = convert(e.locationInWindow, from: nil)
        func at(_ v: CGFloat, _ n: Int) -> Int { max(0, min(n - 1, Int(v * CGFloat(n)))) }
        return (at((p.x - r.minX) / r.width, size.0), at((p.y - r.minY) / r.height, size.1))
    }
    private var last = (-1, -1)
    /// In a split, the first click only gives this pane the keyboard; nothing there is pressed, hovered or scrolled.
    public var pointerNeedsFocus = false
    private var gated: Bool { pointerNeedsFocus && window?.firstResponder !== self }
    /// The tab went away in the middle of a drag: its mouse-up may never come here.
    private func letGo() {
        let (x, y) = last, m = heldMods; guard buttons != 0 || !m.isEmpty else { return }
        buttons = 0; heldMods = []; link?.type { c in c.pointer(x: x, y: y, buttons: 0); for k in m.reversed() { c.key(k, down: false) } }
    }
    private func move(_ e: NSEvent) { guard !gated, let (x, y) = remote(e), (x, y) != last else { return }; last = (x, y); let b = buttons; link?.type { $0.pointer(x: x, y: y, buttons: b) } }
    private func button(_ bit: UInt8, _ down: Bool, _ e: NSEvent) {
        guard live, let (x, y) = remote(e) else { return }
        if down {
            if gated { window?.makeFirstResponder(self); return }
            if window?.firstResponder !== self { window?.makeFirstResponder(self) } else { onFocus?() }
            // The black round the picture is not the far screen: a click there must not press its edge.
            guard picture.frame.contains(convert(e.locationInWindow, from: nil)) else { return }
            endWord()
            // ⇧-click and ⌘-click (Ctrl on a PC) select there as they do here.
            let f = e.modifierFlags; var m: [RemoteKey] = []
            if bit == 1 { if f.contains(.shift) { m.append(.shift) }; if f.contains(.command) { m.append(target == .mac ? .windows : .control) }; if f.contains(.option) { m.append(.alt) } }
            if heldMods.isEmpty, !m.isEmpty { heldMods = m; link?.type { [m] c in for k in m { c.key(k, down: true) } } }
            buttons |= bit
        } else { guard buttons & bit != 0 else { return }; buttons &= ~bit }
        last = (x, y); let b = buttons; link?.type { $0.pointer(x: x, y: y, buttons: b) }
        if !down, buttons == 0, !heldMods.isEmpty { let m = heldMods; heldMods = []; link?.type { c in for k in m.reversed() { c.key(k, down: false) } } }
    }
    private var controlClick = false
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    public override func mouseDown(with e: NSEvent) { if !live { window?.makeFirstResponder(self) }; controlClick = e.modifierFlags.contains(.control); button(controlClick ? 4 : 1, true, e) }
    public override func mouseUp(with e: NSEvent) { button(controlClick ? 4 : 1, false, e) }
    public override func rightMouseDown(with e: NSEvent) { button(4, true, e) }
    public override func rightMouseUp(with e: NSEvent) { button(4, false, e) }
    public override func otherMouseDown(with e: NSEvent) { if e.buttonNumber == 2 { button(2, true, e) } }
    public override func otherMouseUp(with e: NSEvent) { if e.buttonNumber == 2 { button(2, false, e) } }
    /// The first responder may hear of moves anywhere in the window, over what lies on this view too (another pane's login card).
    public override func mouseMoved(with e: NSEvent) { if bounds.contains(convert(e.locationInWindow, from: nil)), !covered(e) { move(e) } }
    private func covered(_ e: NSEvent) -> Bool {
        guard let content = window?.contentView, let top = (content.superview ?? content).hitTest(e.locationInWindow) else { return false }
        return !top.isDescendant(of: self)
    }
    public override func mouseDragged(with e: NSEvent) { move(e) }
    public override func rightMouseDragged(with e: NSEvent) { move(e) }
    public override func otherMouseDragged(with e: NSEvent) { move(e) }
    public override func updateTrackingAreas() {
        super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil))
    }
    private var turnX: CGFloat = 0, turnY: CGFloat = 0
    /// A trackpad's points gathered into thirds of a notch (whole notches where the far end only knows those).
    public override func scrollWheel(with e: NSEvent) {
        guard live, !gated, let (x, y) = remote(e) else { return }
        if e.phase == .began { turnX = 0; turnY = 0 }
        if let link, scrolls {
            let s = Scroll(lineX: Int(e.deltaX), lineY: Int(e.deltaY), x: e.scrollingDeltaX, y: e.scrollingDeltaY, phase: Self.phase(e.phase), momentum: Self.momentum(e.momentumPhase), precise: e.hasPreciseScrollingDeltas, natural: e.isDirectionInvertedFromDevice)
            return link.type { $0.scroll(x: x, y: y, s) }
        }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 3 : 120                 // 40 points of finger = one notch
        turnX += e.scrollingDeltaX * k; turnY += e.scrollingDeltaY * k
        let step: CGFloat = link?.engine is RFBClient ? 120 : 40, dx = (turnX / step).rounded(.towardZero) * step, dy = (turnY / step).rounded(.towardZero) * step
        guard dx != 0 || dy != 0 else { return }
        turnX -= dx; turnY -= dy; link?.type { $0.wheel(x: x, y: y, dx: Int(dx), dy: Int(dy)) }
    }
}
