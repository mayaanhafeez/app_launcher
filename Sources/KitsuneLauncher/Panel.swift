import AppKit

final class LauncherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class LauncherField: NSTextField {
    var routeKey: ((NSEvent) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if routeKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Hover selection rides on `mouseMoved` alone. An enter/exit pair also fires when
/// the list is rebuilt or scrolled under a stationary pointer, and acting on those
/// would let a stale cursor position snatch the selection back from the keyboard;
/// only genuine movement means the mouse is the input device in use.
final class LauncherTable: NSTableView {
    var onHover: ((Int) -> Void)?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onHover?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

@MainActor
final class PanelController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    /// The effect view is a *sibling* behind the card, never its superview: hiding a
    /// superview hides the card with it, which is what `blur = 0` used to do.
    private let container = NSView()
    private let blur = NSVisualEffectView()
    private let card = NSView()
    private let input = LauncherField()
    private let table = LauncherTable()
    private let scroll = NSScrollView()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let modeLabel = NSTextField(labelWithString: "NORMAL")
    private let emptyLabel = NSTextField(labelWithString: "No matches")
    private let tint = TintOverlay()
    private var rows: [DisplayRow] = []
    /// Where the pointer was, and what was focused, when the panel was last shown.
    private var anchorPointer = NSEvent.mouseLocation
    private var anchorWindow: NSRect?
    /// The top edge this showing was anchored at, held so later resizes grow the card
    /// downwards instead of re-anchoring it. Nil until the showing's first resize.
    private var anchoredTop: CGFloat?
    private var themes = ThemeSet()
    private var theme = Theme()
    private var title = "Go"
    private let rowIdentifier = NSUserInterfaceItemIdentifier("kitsune-row")

    // Constraints whose constants are theme-derived and updated on reload.
    private var inputTop: NSLayoutConstraint!
    private var inputLeading: NSLayoutConstraint!
    private var inputTrailing: NSLayoutConstraint!
    private var inputHeight: NSLayoutConstraint!
    private var scrollTop: NSLayoutConstraint!
    private var scrollLeading: NSLayoutConstraint!
    private var scrollTrailing: NSLayoutConstraint!
    private var scrollBottom: NSLayoutConstraint!
    private var noticeLeading: NSLayoutConstraint!
    private var noticeTrailing: NSLayoutConstraint!
    private var noticeBottom: NSLayoutConstraint!
    private var modeTrailing: NSLayoutConstraint!
    private var modeWidth: NSLayoutConstraint!

    /// Modal navigation. `mode` is meaningless while this is false — every key goes
    /// straight to the field, exactly as before.
    /// See `Settings.showSearchOnly`. `MenuController` withholds root's rows; this side
    /// collapses the card around whatever empty list it is handed.
    var showSearchOnly = false
    var vimEnabled = false {
        didSet {
            guard vimEnabled != oldValue else { return }
            mode = .normal
            refreshModeIndicator()
        }
    }
    /// Positional list shortcuts, republished on every config reload.
    var shortcuts = ShortcutSpec() {
        didSet {
            guard shortcuts != oldValue else { return }
            rebuildHints()
            table.reloadData()
        }
    }
    /// One hint per row, parallel to `rows`. Precomputed rather than derived in
    /// `viewFor`, which would re-count the rows above every row it builds.
    private var hints: [String] = []
    private var mode: InputMode = .normal
    /// Held for the process lifetime: the panel controller is owned by the app
    /// delegate and outlives every other object, so there is nothing to tear down.
    private var keyMonitor: Any?
    private var screenObserver: Any?
    private var pendingScreenPlacement: DispatchWorkItem?
    /// Long enough to outlast the notification burst a reconnect emits, short enough that
    /// a panel opened onto a settled display never shows the intermediate frame.
    private static let placementSettleDelay: TimeInterval = 0.2
    /// The app that was frontmost when the panel opened. When it quits, macOS activates
    /// the next app and that app's window takes key from the panel, which reads exactly
    /// like the user clicking away — see `windowDidResignKey`.
    private var hostApp: NSRunningApplication?
    private var pendingResign: DispatchWorkItem?
    private var terminationObserver: Any?
    /// How long a resign is held open while a windowless host might be on its way out.
    /// Only a host with no windows on screen is ever given this grace, so an ordinary
    /// click away still dismisses at once.
    private static let hostQuitGrace: TimeInterval = 0.5
    /// The `CADisplayLink` revealing a fresh showing (`AnyObject` because the type is
    /// macOS 14+), how many frames it has seen, and the timer standing in when it can't.
    private var revealLink: AnyObject?
    private var revealTicks = 0
    private var revealFallback: DispatchWorkItem?
    private static let revealFallbackDelay: TimeInterval = 0.05

    var onQuery: ((String) -> Void)?
    var onActivate: ((DisplayRow) -> Void)?
    var onBack: (() -> Bool)?
    var onDismiss: (() -> Void)?
    var onRowActions: ((DisplayRow) -> Void)?

    init() {
        let panel = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300), styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: false)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isFloatingPanel = true
        // After `isFloatingPanel`, which resets the level to `.floating` as a side effect:
        // set first, the panel silently ran at `.floating` — level with the tint, which
        // then drew over it whenever it was re-ordered front.
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        // AppKit picks an animation for a panel it wasn't told about, and its fade ramps
        // the card's alpha over ~6 frames. Under a rounded, shadowed card that reads as
        // the outline settling by a pixel or two on every open, so the panel appears
        // fully drawn in one frame instead.
        panel.animationBehavior = .none
        panel.acceptsMouseMovedEvents = true
        super.init(window: panel)
        panel.delegate = self
        tint.onClick = { [weak self] in self?.onDismiss?() }
        buildUI(panel)
        apply(theme: theme)
        installKeyMonitor()
        observeScreenChanges()
        observeTerminations()
    }

    /// Settles a held resign the moment the host's termination is announced, rather than
    /// at the end of the grace — every keystroke in between lands in the app macOS
    /// activated instead of the field.
    private func observeTerminations() {
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.pendingResign != nil,
                      let pid, pid == self.hostApp?.processIdentifier else { return }
                self.settleResign()
            }
        }
    }

    /// Every placement input — the screen list, the pointer, the focused window — is read
    /// at `show()` and then held for the showing, so a display set that changes *after*
    /// that read leaves the card anchored in geometry that no longer exists. Plugging a
    /// monitor in moves the global coordinate origin, which is why the symptom was a card
    /// far above its anchor rather than a few pixels out.
    ///
    /// A reconnect can emit several notifications while the display geometry is settling,
    /// so placement is debounced until that burst stops. A hidden panel only needs
    /// `anchoredTop` cleared, since `show()` re-reads the rest.
    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersDidChange() }
        }
    }

    private func screenParametersDidChange() {
        anchoredTop = nil
        guard window?.isVisible == true else {
            pendingScreenPlacement?.cancel()
            pendingScreenPlacement = nil
            return
        }
        schedulePlacement()
    }

    /// Normal mode has to intercept plain characters, and `performKeyEquivalent` is
    /// never sent for them — unmodified keys go straight to the field editor, which is
    /// why the arrow/return handling lives in `doCommandBy`. A local key-down monitor
    /// is the one hook that runs before the field editor sees the event.
    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.consumesInNormalMode(event) } ? nil : event
        }
    }

    private func consumesInNormalMode(_ event: NSEvent) -> Bool {
        guard vimEnabled, let panel = window, panel.isVisible, panel.isKeyWindow else { return false }
        if event.keyCode == 53 {
            // Escape leaves insert mode; in normal mode it keeps its usual meaning, so
            // it is handed on to the existing cancelOperation path.
            guard mode == .insert else { return false }
            enterNormalMode()
            return true
        }
        guard mode == .normal else { return false }
        switch event.keyCode {
        case 125, 126, 36, 76, 123, 48: return false   // arrows, return and tab keep working
        default: return handleNormalMode(event)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(route: String = "root") {
        guard let panel = window else { return }
        pendingScreenPlacement?.cancel()
        cancelPendingResign()
        hostApp = NSWorkspace.shared.frontmostApplication
        captureAnchors()
        resolveTheme()
        captureFocusedWindowIfNeeded()
        input.stringValue = ""
        mode = .normal
        refreshModeIndicator()
        updatePrompt()
        resizeToContent()
        // Transparent until drawn — see `revealWhenDrawn`. Set before ordering in, or
        // the window server composites the undrawn surface at full alpha first.
        panel.alphaValue = 0
        // Before the panel, so the panel is ordered in over a tint that is already there.
        showTint(animated: true, deferReveal: true)
        panel.orderFrontRegardless()
        schedulePlacement()
        panel.makeKey()
        panel.makeFirstResponder(input)
        revealWhenDrawn()
    }

    /// The window server puts a window on screen the moment it is ordered in, but its
    /// content only arrives with the Core Animation commit at the end of this runloop
    /// pass, and is rendered on a later frame still. Until then the window shows whatever
    /// its freshly allocated surface held — caught on camera as a stretched slice of the
    /// wallpaper filling the card, bright against the tint, for a frame or two. It is a
    /// race, so it only sometimes loses, and moving between a 1x and a 2x display makes
    /// it likelier because the surface is reallocated at the new scale.
    ///
    /// So the panel and any tint window it brought in are ordered in transparent and
    /// revealed on the second display-link tick: the flushed commit has been rendered by
    /// then, and two frames is 14ms at 144Hz, 33ms at 60Hz. The timer is the floor for
    /// macOS 13, which has no per-window display link, and for a link that never fires
    /// because its display is asleep.
    private func revealWhenDrawn() {
        cancelReveal()
        CATransaction.flush()
        if #available(macOS 14.0, *), let panel = window {
            let link = panel.displayLink(target: self, selector: #selector(revealTick(_:)))
            link.add(to: .main, forMode: .common)
            revealLink = link
        }
        let fallback = DispatchWorkItem { [weak self] in self?.reveal() }
        revealFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.revealFallbackDelay, execute: fallback)
    }

    @objc private func revealTick(_ link: AnyObject) {
        revealTicks += 1
        if revealTicks >= 2 { reveal() }
    }

    private func reveal() {
        cancelReveal()
        guard let panel = window, panel.isVisible else { return }
        panel.alphaValue = 1
        tint.reveal()
    }

    private func cancelReveal() {
        if #available(macOS 14.0, *) { (revealLink as? CADisplayLink)?.invalidate() }
        revealLink = nil
        revealTicks = 0
        revealFallback?.cancel()
        revealFallback = nil
    }

    func hide() {
        pendingScreenPlacement?.cancel()
        pendingScreenPlacement = nil
        cancelReveal()
        cancelPendingResign()
        hostApp = nil
        input.stringValue = ""
        mode = .normal
        refreshModeIndicator()
        updatePrompt()
        window?.orderOut(nil)
        tint.hide(fade: theme.tint.fade)
    }

    /// Re-anchor once the display geometry has settled — the single debounce both
    /// callers share, since the thing they are waiting out is the same.
    ///
    /// A reconnect emits several screen-change notifications while the global origin and
    /// the screen frames settle, so placing on the first one preserves an intermediate
    /// frame. Login, wake and a newly attached display can also leave AppKit's *first*
    /// snapshot transitional without sending another notification afterwards, which is
    /// why `show()` schedules one too rather than trusting the read it just made.
    ///
    /// Re-anchoring is otherwise forbidden while the panel is up — `captureAnchors` runs
    /// once per showing precisely so the card cannot crawl after the pointer — so this
    /// stays the narrow exception: it fires once per burst, and the row updates that
    /// follow keep hanging from the anchor it leaves behind.
    private func schedulePlacement() {
        pendingScreenPlacement?.cancel()
        var placement: DispatchWorkItem!
        placement = DispatchWorkItem { [weak self] in
            guard let self, self.window?.isVisible == true else { return }
            // A newer burst already replaced this one; only the last claim re-places.
            guard self.pendingScreenPlacement === placement else { return }
            self.captureAnchors()
            self.resizeToContent()
            // The display set may have changed under the tint too: a new display needs
            // covering, a removed one leaves a window over geometry that no longer exists.
            self.showTint(animated: false)
            self.pendingScreenPlacement = nil
        }
        pendingScreenPlacement = placement
        DispatchQueue.main.asyncAfter(deadline: .now() + PanelController.placementSettleDelay,
                                      execute: placement)
    }

    /// The hidden panel has no useful list working set. Reloading with no rows lets
    /// AppKit release its reusable row-view tree, while dropping `rows` releases the
    /// images carried by the last menu. `MenuController` repopulates both before the
    /// next showing.
    func trimHiddenList() {
        guard window?.isVisible != true else { return }
        rows = []
        hints = []
        table.reloadData()
        FileBrowser.clearIconCache()
    }

    func setQuery(_ query: String) {
        guard input.stringValue != query else { return }
        input.stringValue = query
        updatePrompt()
        if let editor = input.currentEditor() {
            editor.selectedRange = NSRange(location: (query as NSString).length, length: 0)
        }
    }

    /// Losing key means "the user went elsewhere" — except when the app the panel opened
    /// over quits underneath it. A quit-when-the-last-window-closes utility does exactly
    /// that a beat after ⌘W, so the panel opened in that beat was dismissed by the system
    /// activating the next app, not by anything the user did.
    ///
    /// Both cases arrive as the same resign, so the host is the only tell: one that has
    /// quit means take key back. One that is still running but has no windows on screen
    /// may be mid-quit, so the decision is held for `hostQuitGrace` and settled by its
    /// termination notification or the deadline, whichever comes first. A host with
    /// windows cannot be the quitting kind, and dismisses at once as before.
    func windowDidResignKey(_ notification: Notification) {
        guard window?.isVisible == true else { return }
        guard let host = hostApp, host.processIdentifier != getpid() else { onDismiss?(); return }
        if Self.hasQuit(host) { return reclaimKey() }
        guard !Self.hasWindowsOnScreen(host) else { onDismiss?(); return }
        cancelPendingResign()
        var settle: DispatchWorkItem!
        settle = DispatchWorkItem { [weak self] in
            guard let self, self.pendingResign === settle else { return }
            self.settleResign()
        }
        pendingResign = settle
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hostQuitGrace, execute: settle)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        cancelPendingResign()
    }

    private func settleResign() {
        cancelPendingResign()
        guard let panel = window, panel.isVisible, !panel.isKeyWindow else { return }
        if let host = hostApp, Self.hasQuit(host) { reclaimKey() } else { onDismiss?() }
    }

    private func cancelPendingResign() {
        pendingResign?.cancel()
        pendingResign = nil
    }

    /// The panel is non-activating, so it can take key back over whatever app macOS just
    /// activated — the same way `show()` takes it over the app it opens on. That app is
    /// the host from here on, so a second quit is handled the same way.
    private func reclaimKey() {
        guard let panel = window else { return }
        hostApp = NSWorkspace.shared.frontmostApplication
        panel.makeKey()
        if panel.firstResponder !== input.currentEditor() { panel.makeFirstResponder(input) }
    }

    /// `isTerminated` is updated from a workspace notification that can trail the
    /// activation it caused; `kill(pid, 0)` asks the kernel directly.
    private static func hasQuit(_ app: NSRunningApplication) -> Bool {
        app.isTerminated || (kill(app.processIdentifier, 0) != 0 && errno == ESRCH)
    }

    /// Normal-layer windows only: menu-bar extras, panels and the desktop sit on other
    /// layers, and an app showing nothing but those is the one a quit-on-close utility
    /// is about to quit. Owner and layer need no Screen Recording grant; only titles do.
    private static func hasWindowsOnScreen(_ app: NSRunningApplication) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return true }
        let pid = app.processIdentifier
        return list.contains {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }
    }

    func update(title: String, rows: [DisplayRow]) {
        // `MenuController` re-emits for reasons that change nothing here — the app scan
        // finishing, a provider returning the rows it returned last time. Reloading on
        // those re-lays the table out and drops the selection back to the first row.
        guard title != self.title || rows != self.rows else { return }
        self.title = title
        self.rows = rows
        rebuildHints()
        updatePrompt()
        // Reload first: `resizeToContent` ends in `setFrame(display: true)`, which lays
        // the table out synchronously and asks for row heights. Resizing before the
        // reload asks with the table's previous, larger row count against the new,
        // shorter `rows` — an out-of-bounds read whenever the list shrinks.
        table.reloadData()
        // The list and the "no matches" label are both suppressed while collapsed:
        // showing either would defeat the point, and the label in particular would keep
        // the card a row tall for a panel that is meant to be only its field.
        scroll.isHidden = isCollapsed
        resizeToContent()
        emptyLabel.isHidden = isCollapsed || !rows.isEmpty
        // A new list starts at the top: leaving an ordinary submenu is a fresh start, so
        // there is no previous place to keep.
        restoreSelection()
    }

    /// Selects a row and paints it. `NSTableView.reloadData()` drops the selection, and
    /// this is the only thing that puts one back, so every path that reloads has to end
    /// here or the panel opens with nothing selected and Return acts on nothing.
    ///
    /// `preferring` keeps the user's place when it is still a real row — a theme reload
    /// must not move the selection in a list they are already navigating. Otherwise the
    /// first row that is not the back row: Return on a freshly opened submenu has to
    /// activate something in it, not walk straight back out.
    ///
    /// Call it *after* `resizeToContent()`, for the same reason `update` reloads before
    /// resizing: repainting walks realized rows, and the table has none until it has been
    /// laid out at its final height.
    private func restoreSelection(preferring previous: Int? = nil) {
        guard let target = Self.selectionTarget(in: rows, preferring: previous) else {
            table.deselectAll(nil)
            repaintSelection()
            return
        }
        table.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
        table.scrollRowToVisible(target)
        repaintSelection()
    }

    /// The row a list should land on, or nil for an empty one. Pure, like `VimKeys` and
    /// `RowActions`, so the rule is testable without a window.
    nonisolated static func selectionTarget(in rows: [DisplayRow], preferring previous: Int?) -> Int? {
        guard !rows.isEmpty else { return nil }
        if let previous, rows.indices.contains(previous), rows[previous].kind != .back {
            return previous
        }
        return rows.firstIndex { $0.kind != .back } ?? 0
    }

    /// The back row carries no shortcut and takes no number, so the hints stay in
    /// step with what `activate(position:)` counts.
    private func rebuildHints() {
        var position = 0
        hints = rows.map { row in
            guard row.kind != .back else { return "" }
            let hint = shortcuts.hint(at: position) ?? ""
            position += 1
            return hint
        }
    }

    /// A problem that outlives one showing — an outstanding config error. The banner
    /// is the only place a launcher with no Dock icon and no main menu can *print* an
    /// error where the user is already looking, and a five-second toast is no use for
    /// one: the save that caused it happened in an editor, with the panel closed.
    var persistentNotice: String? {
        didSet {
            guard persistentNotice != oldValue else { return }
            restoreNotice()
        }
    }

    /// Bumped by every notice, so a transient one that has been replaced — or that
    /// outlived the error it was hiding — does not clear the banner five seconds later.
    private var noticeGeneration = 0

    /// Five seconds, then the banner goes back to whatever is still outstanding rather
    /// than to empty: a transient notice borrows the banner, it does not own it.
    func showNotice(_ message: String) {
        noticeGeneration += 1
        let mine = noticeGeneration
        notice.stringValue = message
        notice.isHidden = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, mine == noticeGeneration else { return }
            restoreNotice()
        }
    }

    private func restoreNotice() {
        noticeGeneration += 1
        notice.stringValue = persistentNotice ?? ""
        notice.isHidden = persistentNotice == nil
    }

    func apply(theme: Theme) {
        themes = ThemeSet(global: theme)
        applyResolved(theme)
    }

    func apply(themes: ThemeSet) {
        self.themes = themes
        resolveTheme()
        if window?.isVisible == true { showTint(animated: false) }
    }

    private func applyResolved(_ theme: Theme) {
        self.theme = theme
        blur.material = theme.blurMaterial
        blur.isHidden = !theme.showsBlur
        // The effect view fills the whole window, so without a mask its square material
        // stays visible in the four corners the card rounds away.
        blur.maskImage = Self.roundedMask(radius: theme.radius)

        card.layer?.backgroundColor = theme.cardBackground.cgColor
        card.layer?.cornerRadius = theme.radius
        card.layer?.cornerCurve = .continuous
        card.layer?.borderWidth = theme.borderWidth
        card.layer?.borderColor = theme.borderColor.cgColor

        let headingFont = theme.font(size: theme.headingSize, weight: theme.labelWeight)
        input.textColor = theme.fg
        input.font = headingFont

        emptyLabel.textColor = theme.detailColor
        emptyLabel.font = theme.font(size: theme.bodySize, weight: theme.detailWeight)

        modeLabel.font = theme.font(size: theme.captionSize, weight: .semibold)
        // Pinned to the wider of the two words so the field never jitters on a mode change.
        modeWidth.constant = ("NORMAL" as NSString)
            .size(withAttributes: [.font: modeLabel.font as Any]).width.rounded(.up)

        notice.textColor = theme.bg
        notice.font = theme.font(size: theme.smallSize, weight: theme.detailWeight)
        notice.layer?.cornerRadius = theme.rowRadius

        let sides = theme.sidePadding
        inputTop.constant = theme.topPadding
        inputLeading.constant = sides + theme.space(theme.rowPaddingX)
        inputTrailing.constant = -(sides + theme.space(theme.rowPaddingX))
        inputHeight.constant = theme.headerHeight
        scrollTop.constant = theme.space(theme.headerGap)
        scrollLeading.constant = sides
        scrollTrailing.constant = -sides
        scrollBottom.constant = -theme.bottomPadding
        noticeLeading.constant = sides
        noticeTrailing.constant = -sides
        noticeBottom.constant = -theme.bottomPadding
        modeTrailing.constant = -(sides + theme.space(theme.rowPaddingX))
        refreshModeIndicator()

        table.intercellSpacing = NSSize(width: 0, height: theme.space(theme.rowGap))
        table.rowHeight = theme.rowHeight(hasDetail: false)
        // Read before the reload discards it; `update` cannot put it back, because it
        // early-returns whenever the rows are unchanged — which a reload usually leaves
        // them, the menu being the same menu.
        let selected = table.selectedRow
        table.reloadData()
        updatePrompt()
        // A theme can move the panel or change its width, so it re-anchors rather than
        // holding the top edge the previous theme's geometry put there.
        anchoredTop = nil
        resizeToContent()
        restoreSelection(preferring: selected)
    }


    // MARK: - Sizing

    /// Read once per showing rather than per resize. `resizeToContent` runs on every
    /// keystroke, and an Accessibility lookup is a cross-process call — but the
    /// pointer matters too: re-reading it would let the panel hop displays, or crawl
    /// after the mouse, while the user is typing into it.
    private func captureAnchors() {
        anchoredTop = nil
        anchorPointer = NSEvent.mouseLocation
        anchorWindow = nil
        captureFocusedWindowIfNeeded()
    }

    private func captureFocusedWindowIfNeeded() {
        let needsWindow = theme.position == .activeWindow || theme.screen == .active
        if needsWindow, anchorWindow == nil { anchorWindow = FocusedWindow.frame() }
    }

    private func resolveTheme() {
        let screens = NSScreen.screens
        let index = panelScreenIndex(screens)
        guard screens.indices.contains(index) else { return applyResolved(themes.global) }
        applyResolved(theme(forScreen: screens[index], at: index))
    }

    private func panelScreenIndex(_ screens: [NSScreen]) -> Int {
        PanelPlacement.screenIndex(themes.global.screen, screens: screens.map(\.frame),
                                   pointer: anchorPointer, focusedWindow: anchorWindow)
    }

    private func theme(forScreen screen: NSScreen, at index: Int) -> Theme {
        let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.stringValue
        return themes.resolved(screenNumber: number, localizedName: screen.localizedName, isMain: index == 0).theme
    }

    /// Whether to tint, and over which displays, is the *panel's* display's call — its
    /// resolved theme is the one the user is looking at. Under `screens = "all"` every
    /// other display is then washed in its own resolved theme, so one that sets its own
    /// palette, or `tint = false`, keeps that.
    private func showTint(animated: Bool, deferReveal: Bool = false) {
        let spec = theme.tint
        guard spec.isVisible else { return tint.hide(fade: 0) }
        let screens = NSScreen.screens
        let panelIndex = panelScreenIndex(screens)
        var targets: [TintOverlay.Target] = []
        for (index, screen) in screens.enumerated() {
            if index == panelIndex {
                targets.append(.init(frame: screen.frame, theme: theme))
            } else if spec.screens == .all {
                let own = theme(forScreen: screen, at: index)
                if own.tint.isVisible { targets.append(.init(frame: screen.frame, theme: own)) }
            }
        }
        tint.show(targets, animated: animated, deferReveal: deferReveal)
    }

    /// The card is content-sized like the omarchy menu: it shrinks to the rows it
    /// holds and only scrolls once it hits the screen-fraction cap.
    private func resizeToContent() {
        guard let panel = window else { return }
        let screens = NSScreen.screens
        let index = PanelPlacement.screenIndex(theme.screen, screens: screens.map(\.frame),
                                               pointer: anchorPointer, focusedWindow: anchorWindow)
        let visible = screens.indices.contains(index)
            ? screens[index].visibleFrame
            : NSRect(x: 0, y: 0, width: 1440, height: 900)

        let edges = theme.topPadding + theme.bottomPadding
        // The gap below the field belongs to the list, so it goes with it. Left in, a
        // collapsed card carries a strip of padding under the field that reads as a
        // clipped first row.
        let chrome = edges + theme.headerHeight + (isCollapsed ? 0 : theme.space(theme.headerGap))
        let cap = max(theme.headerHeight + edges, visible.height * theme.maxHeight)
        let height = min(chrome + contentHeight(), cap).rounded()
        let width = min(theme.width, visible.width - theme.sidePadding * 2).rounded()

        var frame = PanelPlacement.frame(
            size: NSSize(width: width, height: height),
            visible: visible,
            anchor: theme.position,
            offset: CGPoint(x: theme.offsetX, y: theme.offsetY),
            pointer: anchorPointer,
            focusedWindow: anchorWindow
        )
        // Anchor once per showing, then hang from that top edge: a late row update — a
        // provider answering, the app scan finishing — must resize the card, not move it.
        if let top = anchoredTop { frame = PanelPlacement.hanging(frame, from: top, visible: visible) }
        anchoredTop = frame.maxY

        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        // The shadow is derived from the masked content, so it has to be recomputed
        // whenever the card resizes or it keeps the previous outline.
        panel.invalidateShadow()
    }

    /// A resizable rounded-rect mask: the centre stretches, the corners don't.
    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    /// Collapsed to the field alone. Keyed on the list being empty rather than on the
    /// query, so it covers both halves of what `show_search_only` means: the opening
    /// with nothing typed, and a search that has come back with nothing.
    private var isCollapsed: Bool { showSearchOnly && rows.isEmpty }

    private func contentHeight() -> CGFloat {
        if isCollapsed { return 0 }
        guard !rows.isEmpty else { return theme.rowHeight(hasDetail: false) }
        let spacing = theme.space(theme.rowGap)
        return rows.indices.reduce(CGFloat.zero) { total, index in total + height(ofRow: index) + spacing }
    }

    private func showsDetail(_ row: DisplayRow) -> Bool {
        guard !row.detail.isEmpty else { return false }
        switch theme.detailMode {
        case "always": return true
        case "never": return false
        default: return !input.stringValue.isEmpty
        }
    }

    private func height(ofRow index: Int) -> CGFloat {
        // AppKit can ask about a row that no longer exists mid-reload.
        guard rows.indices.contains(index) else { return theme.rowHeight(hasDetail: false) }
        let row = rows[index]
        let base = theme.rowHeight(hasDetail: showsDetail(row))
        // The drilldown divider gets its own strip of height above the row it marks.
        return row.section == "drilldown-start" && index > 0 ? base + theme.space(theme.dividerHeight) : base
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: rowIdentifier, owner: self) as? RowView) ?? RowView(identifier: rowIdentifier)
        cell.configure(item: rows[row], theme: theme, showDetail: showsDetail(rows[row]),
                       showDivider: rows[row].section == "drilldown-start" && row > 0,
                       shortcut: hints.indices.contains(row) ? hints[row] : "")
        cell.setSelected(row == table.selectedRow, theme: theme)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { repaintSelection() }

    /// Selection is painted by the row itself, so every realized row has to be told.
    /// `makeIfNecessary: false` keeps this to the handful the table has built.
    private func repaintSelection() {
        let selected = table.selectedRow
        for row in rows.indices {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? RowView)?.setSelected(row == selected, theme: theme)
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { height(ofRow: row) }

    // MARK: - Input

    func controlTextDidChange(_ obj: Notification) {
        // Text reaching the field means we are typing: a dead key or IME commit can
        // bypass the monitor, and the indicator must never claim NORMAL while it edits.
        if vimEnabled, mode == .normal {
            mode = .insert
            refreshModeIndicator()
        }
        updatePrompt()
        onQuery?(input.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)): moveSelection(-1); return true
        case #selector(NSResponder.moveDown(_:)): moveSelection(1); return true
        case #selector(NSResponder.insertNewline(_:)): activateSelection(); return true
        case #selector(NSResponder.cancelOperation(_:)): escape(); return true
        case #selector(NSResponder.moveLeft(_:)) where input.stringValue.isEmpty: _ = goBack(); return true
        // Tab carries no modifier, so `performKeyEquivalent` is never sent for it and
        // `routeKey` cannot see it; this is the only path that does. Left unhandled it
        // would move focus out of the field.
        case #selector(NSResponder.insertTab(_:)): showRowActions(); return true
        default: return false
        }
    }

    private func routeKey(_ event: NSEvent) -> Bool {
        // Editing keys are resolved *before* list shortcuts, and that precedence is the
        // deliberate half of this: `shortcuts.keys` defaults to digits, which collide
        // with nothing, but a config that puts letters there would otherwise swallow
        // ⌘C — and with no Edit menu in the process there is no second way to copy,
        // whereas the row that chord would have picked is still an arrow key away.
        // `sendAction(to: nil)` walks the responder chain from the field editor exactly
        // as a nil-targeted Edit menu item does, so `NSTextView` does the actual work
        // and its selection and undo registration stay consistent. No editor means the
        // panel is not taking text, and the chord is somebody else's.
        if input.currentEditor() != nil,
           let editing = EditingKeys.action(characters: event.charactersIgnoringModifiers ?? "",
                                            modifiers: event.modifierFlags),
           NSApp.sendAction(editing.selector, to: nil, from: input) {
            return true
        }
        // Shortcuts are modified keys, so `performKeyEquivalent` does deliver them and
        // this runs before the plain-key cases below can claim one.
        if let position = shortcuts.position(for: event.charactersIgnoringModifiers ?? "",
                                             modifiers: event.modifierFlags) {
            return activate(position: position)
        }
        // ⌘↩ is the other way into the row's actions, and has to be claimed before the
        // bare Return cases below, which would activate the row instead.
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) {
            showRowActions()
            return true
        }
        switch event.keyCode {
        case 53: escape(); return true
        case 125: moveSelection(1); return true
        case 126: moveSelection(-1); return true
        case 36, 76: activateSelection(); return true
        case 123 where input.stringValue.isEmpty: return goBack()
        default: break
        }
        guard vimEnabled, mode == .normal else { return false }
        return handleNormalMode(event)
    }

    private func handleNormalMode(_ event: NSEvent) -> Bool {
        switch VimKeys.normalModeAction(characters: event.charactersIgnoringModifiers ?? "",
                                        modifiers: event.modifierFlags) {
        case .moveDown: moveSelection(1)
        case .moveUp: moveSelection(-1)
        case .beginSearch, .substitute: enterInsertMode(clearing: true)
        case .insertAtCursor: enterInsertMode()
        case .insertAtEnd: enterInsertMode(cursorAtEnd: true)
        case .ignore: break
        case .passThrough: return false
        }
        return true
    }

    private func enterNormalMode() {
        mode = .normal
        refreshModeIndicator()
    }

    private func enterInsertMode(clearing: Bool = false, cursorAtEnd: Bool = false) {
        if clearing {
            input.stringValue = ""
            onQuery?("")
        }
        mode = .insert
        window?.makeFirstResponder(input)
        if let editor = input.currentEditor(), clearing || cursorAtEnd {
            let end = (input.stringValue as NSString).length
            editor.selectedRange = NSRange(location: end, length: 0)
        }
        refreshModeIndicator()
        updatePrompt()
    }

    private func refreshModeIndicator() {
        modeLabel.isHidden = !vimEnabled
        guard vimEnabled else {
            inputTrailing.constant = -(theme.sidePadding + theme.space(theme.rowPaddingX))
            return
        }
        modeLabel.stringValue = mode == .normal ? "NORMAL" : "INSERT"
        modeLabel.textColor = mode == .normal ? theme.fgMuted : theme.accent
        inputTrailing.constant = -(theme.sidePadding + theme.space(theme.rowPaddingX)
                                   + modeWidth.constant + theme.space(theme.iconGap))
    }

    private func escape() {
        switch EscapeStep.next(query: input.stringValue) {
        case .clearQuery:
            input.stringValue = ""
            updatePrompt()
            onQuery?("")
        case .back:
            _ = goBack()
        }
    }

    private func goBack() -> Bool {
        let handled = onBack?() == true
        if !handled { onDismiss?() }
        return true
    }

    private func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let current = table.selectedRow < 0 ? 0 : table.selectedRow
        let next = (current + delta + rows.count) % rows.count
        table.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    /// Positional shortcuts count the rows the user can act on, so the back row —
    /// chrome rather than an item — is skipped and the first key stays on the first
    /// real row whichever end the back row sits at. A key past the end of the list is
    /// still swallowed: it is a shortcut the user pressed, not text for the field.
    private func activate(position: Int) -> Bool {
        let actionable = rows.indices.filter { rows[$0].kind != .back }
        guard actionable.indices.contains(position) else { return true }
        let index = actionable[position]
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        onActivate?(rows[index])
        return true
    }

    private func showRowActions() {
        let index = table.selectedRow < 0 ? 0 : table.selectedRow
        guard rows.indices.contains(index) else { return }
        onRowActions?(rows[index])
    }

    private func activateSelection() {
        let index = table.selectedRow < 0 ? 0 : table.selectedRow
        if rows.indices.contains(index) { onActivate?(rows[index]) }
    }

    /// The prompt is the field's own placeholder rather than a label laid over the
    /// field: a label can only approximate the field editor's text origin, and the
    /// couple of points it was off by showed up as the caret sitting inside the "G".
    private func updatePrompt() {
        input.placeholderAttributedString = NSAttributedString(
            string: "\(title)...",
            attributes: [.font: input.font as Any, .foregroundColor: theme.fgMuted]
        )
        if !rows.isEmpty { table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count)) }
    }

    private func buildUI(_ panel: NSPanel) {
        blur.state = .active
        blur.blendingMode = .behindWindow
        panel.contentView = container
        blur.wantsLayer = true
        card.wantsLayer = true
        // Order matters: the effect view is added first so the card draws over it.
        [blur, card].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; container.addSubview($0) }
        [input, scroll, emptyLabel, notice, modeLabel].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; card.addSubview($0) }

        input.isBordered = false
        input.isBezeled = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.delegate = self
        input.cell?.isScrollable = true
        input.routeKey = { [weak self] event in self?.routeKey(event) ?? false }

        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.delegate = self
        table.dataSource = self
        table.style = .plain
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.target = self
        table.action = #selector(click)
        table.onHover = { [weak self] row in self?.hover(row: row) }
        scroll.documentView = table
        scroll.hasVerticalScroller = false
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        modeLabel.alignment = .right
        modeLabel.isHidden = true

        notice.wantsLayer = true
        notice.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.92).cgColor
        notice.alignment = .center
        notice.isHidden = true

        inputTop = input.topAnchor.constraint(equalTo: card.topAnchor)
        inputLeading = input.leadingAnchor.constraint(equalTo: card.leadingAnchor)
        inputTrailing = input.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        inputHeight = input.heightAnchor.constraint(equalToConstant: 30)
        scrollTop = scroll.topAnchor.constraint(equalTo: input.bottomAnchor)
        scrollLeading = scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor)
        scrollTrailing = scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        scrollBottom = scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        noticeLeading = notice.leadingAnchor.constraint(equalTo: card.leadingAnchor)
        noticeTrailing = notice.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        noticeBottom = notice.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        modeTrailing = modeLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor)
        modeWidth = modeLabel.widthAnchor.constraint(equalToConstant: 48)

        NSLayoutConstraint.activate([
            blur.leadingAnchor.constraint(equalTo: container.leadingAnchor), blur.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            blur.topAnchor.constraint(equalTo: container.topAnchor), blur.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            card.leadingAnchor.constraint(equalTo: container.leadingAnchor), card.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            card.topAnchor.constraint(equalTo: container.topAnchor), card.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            inputTop, inputLeading, inputTrailing, inputHeight,
            scrollTop, scrollLeading, scrollTrailing, scrollBottom,
            emptyLabel.centerXAnchor.constraint(equalTo: card.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            modeTrailing, modeWidth, modeLabel.centerYAnchor.constraint(equalTo: input.centerYAnchor),
            noticeLeading, noticeTrailing, noticeBottom,
            notice.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    /// Single click activates: the panel is a menu, and a menu opens on one click.
    @objc private func click() {
        guard rows.indices.contains(table.clickedRow) else { return }
        onActivate?(rows[table.clickedRow])
    }

    /// Hover and the arrow keys drive the same single cursor — whichever moved last wins.
    private func hover(row index: Int) {
        guard rows.indices.contains(index), index != table.selectedRow else { return }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
    }
}

final class RowView: NSTableCellView {
    /// SF Symbols are SVG-backed, and `NSImage(systemSymbolName:)` measures ~18us a
    /// call. That is nothing on its own and everything in aggregate: `configure` runs
    /// for every visible row on every reload, and a reload is every keystroke — about
    /// 0.37ms per keypress for twenty rows, which was more than the whole fuzzy match
    /// cost beside it.
    ///
    /// Safe to share one instance per name because nothing here mutates the image:
    /// the size comes from constraints and the tint is set on the image *view*
    /// (`contentTintColor`), not the image. `MenuBarItem.tinted` paints into a copy
    /// for exactly the opposite reason — it does need to mutate one.
    ///
    /// Unbounded by design: the key space is the set of symbol names a config names,
    /// which is small, fixed at reload, and already resident as row data.
    private static var symbolCache: [String: NSImage] = [:]

    private static func symbolImage(_ name: String) -> NSImage? {
        if let cached = symbolCache[name] { return cached }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        symbolCache[name] = image
        return image
    }

    private let selectionBackground = NSView()
    private let selectionBar = NSView()
    private let divider = NSView()
    private let iconView = NSImageView()
    private let symbol = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let shortcut = NSTextField(labelWithString: "")
    private let column = NSStackView()
    private let chevron = NSImageView(image: NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil) ?? NSImage())
    private var theme = Theme()

    private var selectionTop: NSLayoutConstraint!
    private var selectionLeading: NSLayoutConstraint!
    private var selectionTrailing: NSLayoutConstraint!
    private var dividerHeight: NSLayoutConstraint!
    private var dividerTop: NSLayoutConstraint!
    private var columnTrailing: NSLayoutConstraint!
    private var barWidth: NSLayoutConstraint!
    private var barLeading: NSLayoutConstraint!
    private var iconLeading: NSLayoutConstraint!
    private var iconWidth: NSLayoutConstraint!
    private var iconHeight: NSLayoutConstraint!
    private var symbolLeading: NSLayoutConstraint!
    private var symbolWidth: NSLayoutConstraint!
    private var symbolHeight: NSLayoutConstraint!
    private var columnLeading: NSLayoutConstraint!
    private var chevronTrailing: NSLayoutConstraint!
    private var chevronWidth: NSLayoutConstraint!
    private var shortcutTrailing: NSLayoutConstraint!

    convenience init(identifier: NSUserInterfaceItemIdentifier) {
        self.init(frame: .zero)
        self.identifier = identifier
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        [selectionBackground, divider].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; $0.wantsLayer = true; addSubview($0) }
        [selectionBar, iconView, symbol, column, shortcut, chevron].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        selectionBar.wantsLayer = true

        iconView.imageScaling = .scaleProportionallyUpOrDown
        shortcut.alignment = .right
        // The hint is fixed-size chrome: the label column truncates around it.
        shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcut.setContentHuggingPriority(.required, for: .horizontal)
        detail.lineBreakMode = .byTruncatingTail
        label.lineBreakMode = .byTruncatingTail

        column.orientation = .vertical
        column.alignment = .leading
        column.distribution = .fill
        column.setViews([label, detail], in: .top)
        column.setHuggingPriority(.defaultHigh, for: .vertical)
        // Long labels truncate inside the column instead of pushing the chevron out.
        [label, detail].forEach {
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            $0.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        selectionTop = selectionBackground.topAnchor.constraint(equalTo: topAnchor)
        selectionLeading = selectionBackground.leadingAnchor.constraint(equalTo: leadingAnchor)
        selectionTrailing = selectionBackground.trailingAnchor.constraint(equalTo: trailingAnchor)
        dividerHeight = divider.heightAnchor.constraint(equalToConstant: 1)
        dividerTop = divider.topAnchor.constraint(equalTo: topAnchor)
        columnTrailing = column.trailingAnchor.constraint(lessThanOrEqualTo: shortcut.leadingAnchor)
        // Hung off the chevron rather than the row edge, so a hint sits the same
        // distance from the edge whether or not its row draws a chevron — the
        // chevron keeps its width when hidden.
        shortcutTrailing = shortcut.trailingAnchor.constraint(equalTo: chevron.leadingAnchor)
        barWidth = selectionBar.widthAnchor.constraint(equalToConstant: 0)
        barLeading = selectionBar.leadingAnchor.constraint(equalTo: selectionBackground.leadingAnchor)
        iconLeading = iconView.leadingAnchor.constraint(equalTo: selectionBackground.leadingAnchor)
        iconWidth = iconView.widthAnchor.constraint(equalToConstant: 24)
        iconHeight = iconView.heightAnchor.constraint(equalToConstant: 24)
        symbolLeading = symbol.leadingAnchor.constraint(equalTo: selectionBackground.leadingAnchor)
        symbolWidth = symbol.widthAnchor.constraint(equalToConstant: 18)
        symbolHeight = symbol.heightAnchor.constraint(equalToConstant: 18)
        columnLeading = column.leadingAnchor.constraint(equalTo: leadingAnchor)
        chevronTrailing = chevron.trailingAnchor.constraint(equalTo: selectionBackground.trailingAnchor)
        chevronWidth = chevron.widthAnchor.constraint(equalToConstant: 9)

        NSLayoutConstraint.activate([
            selectionTop, selectionLeading, selectionTrailing,
            selectionBackground.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor), divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            dividerTop, dividerHeight,
            barWidth, barLeading,
            selectionBar.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor),
            selectionBar.heightAnchor.constraint(equalTo: selectionBackground.heightAnchor, multiplier: 0.55),
            iconLeading, iconWidth, iconHeight, iconView.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor),
            symbolLeading, symbolWidth, symbolHeight, symbol.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor),
            columnLeading, column.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor), columnTrailing,
            shortcutTrailing, shortcut.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor),
            chevronTrailing, chevronWidth, chevron.centerYAnchor.constraint(equalTo: selectionBackground.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: DisplayRow, theme: Theme, showDetail: Bool, showDivider: Bool, shortcut hint: String) {
        self.theme = theme

        let dividerStrip = showDivider ? theme.space(theme.dividerHeight) : 0
        selectionTop.constant = dividerStrip
        dividerTop.constant = (dividerStrip / 2).rounded()
        dividerHeight.constant = showDivider ? 1 : 0
        divider.isHidden = !showDivider
        divider.layer?.backgroundColor = theme.dividerColor.cgColor

        let inset = theme.space(theme.selectionInset)
        selectionLeading.constant = inset
        selectionTrailing.constant = -inset

        let gutter = theme.space(theme.rowPaddingX)
        let slot = theme.space(theme.iconSlot)
        barWidth.constant = theme.space(theme.selectionBar)
        barLeading.constant = 0
        columnLeading.constant = inset + theme.labelInset
        chevronTrailing.constant = -gutter
        chevronWidth.constant = theme.captionSize
        columnTrailing.constant = -theme.space(theme.iconGap)

        iconView.image = item.image
        iconView.isHidden = item.image == nil
        iconWidth.constant = theme.iconSize + theme.space(6)
        iconHeight.constant = theme.iconSize + theme.space(6)
        iconLeading.constant = gutter + (slot - iconWidth.constant) / 2

        symbol.image = item.image == nil && !item.symbol.isEmpty ? Self.symbolImage(item.symbol) : nil
        symbol.isHidden = symbol.image == nil
        symbolWidth.constant = theme.iconSize
        symbolHeight.constant = theme.iconSize
        symbolLeading.constant = gutter + (slot - theme.iconSize) / 2

        label.stringValue = item.label
        label.font = theme.font(size: theme.bodySize, weight: theme.labelWeight)
        detail.stringValue = item.detail
        detail.font = theme.font(size: theme.smallSize, weight: theme.detailWeight)
        detail.isHidden = !showDetail
        column.spacing = theme.space(theme.labelGap)

        // Empty and hidden, the label measures zero wide, which puts the column's
        // trailing limit back exactly where the chevron alone used to put it.
        shortcut.stringValue = hint
        shortcut.isHidden = hint.isEmpty
        shortcut.font = theme.font(size: theme.captionSize, weight: .semibold)
        shortcutTrailing.constant = hint.isEmpty ? 0 : -theme.space(theme.iconGap)

        selectionBackground.layer?.cornerRadius = theme.rowRadius
        selectionBackground.layer?.cornerCurve = .continuous
        selectionBar.layer?.cornerRadius = min(theme.rowRadius, barWidth.constant / 2)
        chevron.isHidden = item.kind != .menu
        layer?.cornerRadius = theme.rowRadius
        layer?.cornerCurve = .continuous
    }

    /// Omarchy's selection: a low-alpha fill plus accent-tinted text, rather than an
    /// inverted accent slab.
    func setSelected(_ selected: Bool, theme: Theme) {
        selectionBackground.layer?.backgroundColor = selected ? theme.selectionFill.cgColor : NSColor.clear.cgColor
        selectionBar.layer?.backgroundColor = selected ? theme.selectionText.cgColor : NSColor.clear.cgColor
        label.textColor = selected ? theme.selectionText : theme.fg
        detail.textColor = selected ? theme.selectionText.withAlphaComponent(theme.detailAlpha) : theme.detailColor
        symbol.contentTintColor = selected ? theme.selectionText : theme.fg
        shortcut.textColor = selected ? theme.selectionText : theme.chevronColor
        chevron.contentTintColor = selected ? theme.selectionText : theme.chevronColor
    }
}
