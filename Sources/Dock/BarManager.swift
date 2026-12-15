import AppKit

/// What the frontmost app has asked of the Dock, through its presentation options.
enum DockRequest: Equatable {
    case none, autoHide, hide

    /// A game in a borderless full-screen window hides the Dock. A full-screen app asks for it to
    /// auto-hide too, but that only affects its own display, which the full-screen check handles.
    init(_ options: NSApplication.PresentationOptions) {
        if options.contains(.fullScreen) {
            self = .none
        } else if options.contains(.hideDock) {
            self = .hide
        } else if options.contains(.autoHideDock) {
            self = .autoHide
        } else {
            self = .none
        }
    }
}

/// Moves items to the Trash through Finder, for what DeskKit itself may not move (a protected app,
/// say): Finder asks for an administrator's password where one is needed, as the Dock's own Trash
/// does, and explains any other failure. The first time, macOS asks to let DeskKit control Finder.
enum FinderTrash {
    static func move(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // Off the main thread: the reply waits for the permission and password prompts.
        DispatchQueue.global(qos: .userInitiated).async {
            let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
            let delete = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEDelete),
                                                targetDescriptor: finder, returnID: AEReturnID(kAutoGenerateReturnID),
                                                transactionID: AETransactionID(kAnyTransactionID))
            let items = NSAppleEventDescriptor.list()
            for url in urls { items.insert(NSAppleEventDescriptor(fileURL: url), at: 0) }
            delete.setParam(items, forKeyword: keyDirectObject)
            do {
                _ = try delete.sendEvent(options: [.waitForReply], timeout: 300)
            } catch {
                appLog.error("Finder didn't move it to the Trash: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Keeps one bar on every display except the one the real Dock is on, mirrors the Dock's
/// contents and settings into them, and carries out what the bars are asked to do.
///
/// It never watches the pointer system-wide: each bar hears about it only while the pointer is over
/// it (or over the edge sensor of a hidden bar), and with a single display, where no bar can show,
/// it stops following the Dock and other apps' windows altogether.
@MainActor
final class BarManager: NSObject {
    let label = LabelPanel()
    private let makeAppMenu: () -> NSMenu
    private var bars: [CGDirectDisplayID: BarController] = [:]
    private var prefs = DockPrefs()
    private var tiles: [Tile] = []
    private var icons: [String: NSImage] = [:]
    private let iconStore = IconStore()
    private var dockDisplay: CGDirectDisplayID?
    private var visibleFrames: [CGDirectDisplayID: NSRect] = [:]
    private var prefsTimer: Timer?
    private var coverTimer: Timer?
    private var pointerTimer: Timer?
    private var dockWatchTimer: Timer?
    private var dockWatchTicks = 0
    private var fullScreenRecheck: Timer?
    private var appRequest = DockRequest.none
    private var presentationObservation: NSKeyValueObservation?
    private var openableCache: [String: Bool] = [:]
    private var ticks = 0
    private var displays: [(screen: NSScreen, id: CGDirectDisplayID)] = []
    private var displayUUIDs: [CGDirectDisplayID: String] = [:]
    private var plistModified = 0
    private static let dockPlist = NSHomeDirectory() + "/Library/Preferences/com.apple.dock.plist"
    private let running = RunningApps()
    private let windowKeeper = WindowKeeper()

    /// Shows the window picker for an app clicked in a bar (its icon's frame on screen, and the edge
    /// the bar is on). Returns whether it did, which it only does for apps with several windows.
    var pickWindow: ((NSRunningApplication, NSRect, DockOrientation) -> Bool)?

    init(appMenu: @escaping () -> NSMenu) {
        makeAppMenu = appMenu
        super.init()
    }

    /// Takes every bar down and stops watching, for when the tool is turned off.
    func stop() {
        for timer in [prefsTimer, coverTimer, pointerTimer, dockWatchTimer, fullScreenRecheck] { timer?.invalidate() }
        prefsTimer = nil
        coverTimer = nil
        pointerTimer = nil
        dockWatchTimer = nil
        fullScreenRecheck = nil
        presentationObservation = nil
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        windowKeeper.stop()
        for bar in bars.values { bar.close() }
        bars.removeAll()
    }

    func start() {
        prefs = DockPrefs.read()
        refreshDisplays()
        dockDisplay = findDockDisplay()
        rebuildTiles(force: true)
        rebuildBars()
        checkFullScreen()
        checkAppRequest()
        windowKeeper.strips = { [unowned self] in self.bars.values.compactMap(\.keepClearStrip) }
        updateActivity()

        // The frontmost app's request changes as apps come and go from the front, or as a game
        // enters and leaves its full-screen window.
        presentationObservation = NSApp.observe(\.currentSystemPresentationOptions) { [weak self] _, _ in
            Task { @MainActor in self?.checkAppRequest() }
        }

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(appWillLaunch(_:)), name: NSWorkspace.willLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(appDidLaunch(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        // Apps usually change between regular and background as they activate or deactivate.
        for name in [NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didDeactivateApplicationNotification] {
            workspace.addObserver(self, selector: #selector(appsChanged(_:)), name: name, object: nil)
        }
    }

    private func repeatingTimer(_ interval: TimeInterval, _ selector: Selector) -> Timer {
        let timer = Timer(timeInterval: interval, target: self, selector: selector, userInfo: nil, repeats: true)
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    /// Whether any bar can show at all: not with a single display, unless a bar is wanted beside the Dock.
    private var barsCanShow: Bool {
        displays.count > 1 || Settings.shared.showOnDockDisplay
    }

    /// Following the Dock's settings and display, and checking for covering windows, only matter
    /// while a bar can show; on one display DeskKit goes quiet until another display arrives.
    private func updateActivity() {
        if barsCanShow {
            if prefsTimer == nil {
                prefsTimer = repeatingTimer(2, #selector(prefsTick(_:)))
                refreshPrefs(force: true)
            }
        } else {
            for timer in [prefsTimer, dockWatchTimer] { timer?.invalidate() }
            prefsTimer = nil
            dockWatchTimer = nil
        }
        updateCoverPolling()
        updateWindowKeeper()
    }

    // MARK: Model

    private func rebuildTiles(force: Bool = false) {
        let new = TileBuilder.build(prefs: prefs, running: running.apps)
        guard force || new != tiles else { return }
        tiles = new
        icons = iconStore.icons(for: new)
        for bar in bars.values { configure(bar) }
    }

    /// The screens and their display IDs, refreshed when displays change (reading the ID builds a
    /// dictionary each time, and the Dock check runs often while the pointer pushes an edge).
    private func refreshDisplays() {
        displays = NSScreen.screens.map { ($0, $0.displayID) }
        displayUUIDs = Dictionary(displays.compactMap { display in display.screen.displayUUID.map { (display.id, $0) } },
                                  uniquingKeysWith: { first, _ in first })
    }

    private func screen(for id: CGDirectDisplayID) -> NSScreen? {
        displays.first { $0.id == id }?.screen
    }

    private func configure(_ bar: BarController) {
        bar.configure(screen: screen(for: bar.displayID) ?? bar.screen, tiles: tiles, icons: icons, prefs: prefs,
                      dockTiles: measuredDockTiles)
    }

    /// How deep a strip the Dock reserves along its edge of `screen` (none where it isn't, or hides).
    private func reservedDepth(of screen: NSScreen) -> CGFloat {
        let frame = screen.frame, visible = screen.visibleFrame
        switch prefs.orientation {
        case .bottom: return visible.minY - frame.minY
        case .left: return visible.minX - frame.minX
        case .right: return frame.maxX - visible.maxX
        }
    }

    /// The tile sizes the real Dock can be showing right now, read from the strip it reserves on its
    /// display. Its setting isn't among them when it has shrunk its icons to fit (by its own rule, which
    /// stops shorter than the bars' estimate), and while it's being resized. Nil when it hides, or a
    /// full-screen app covers its display: there's no strip then.
    private var measuredDockTiles: Range<CGFloat>? {
        guard !prefs.autohide, let dockDisplay, let screen = screen(for: dockDisplay) else { return nil }
        let tiles = BarMetrics.tiles(reserving: reservedDepth(of: screen))
        return tiles.lowerBound >= 16 ? tiles : nil
    }

    private func rebuildBars() {
        let ids = Set(displays.map(\.id))
        for (id, bar) in bars where !ids.contains(id) {
            bar.close()
            bars[id] = nil
        }
        for (screen, id) in displays {
            let bar = bars[id] ?? BarController(screen: screen, manager: self)
            bars[id] = bar
            bar.isDockDisplay = id == dockDisplay
            bar.appRequest = appRequest
            configure(bar)
            bar.updateVisibility(.fade)
            visibleFrames[id] = screen.visibleFrame
        }
        appLog.info("Bars: \(self.bars.count, privacy: .public) displays, Dock on \(self.dockDisplay ?? 0, privacy: .public), \(self.tiles.count, privacy: .public) tiles, showing \(Double(self.measuredDockTiles?.lowerBound ?? 0), privacy: .public) pt or a little more")
    }

    /// The display whose visible frame is inset on the Dock's edge.
    private func findDockDisplay() -> CGDirectDisplayID? {
        var best: (id: CGDirectDisplayID, inset: CGFloat)?
        for (screen, id) in displays {
            let inset = reservedDepth(of: screen)
            if inset > 0.5 && inset > (best?.inset ?? 0) { best = (id, inset) }
        }
        if let best { return best.id }
        // No inset anywhere. An auto-hiding Dock shows none, so assume the main screen;
        // otherwise the Dock's display is probably showing a full-screen app, so keep what we had.
        if !prefs.autohide, let dockDisplay, screen(for: dockDisplay) != nil { return dockDisplay }
        return displays.first?.id
    }

    /// Moves the bars around when the Dock has moved to another display, and follows changes in
    /// the displays' visible frames.
    private func checkDockDisplay() {
        let id = findDockDisplay()
        if id != dockDisplay {
            appLog.info("Dock moved from display \(self.dockDisplay ?? 0, privacy: .public) to \(id ?? 0, privacy: .public)")
            dockDisplay = id
            for bar in bars.values where bar.isDockDisplay != (bar.displayID == id) {
                bar.isDockDisplay = bar.displayID == id
                configure(bar)
                bar.updateVisibility(.fade)
            }
        }
        // A resized Dock changes its display's visible frame, and every bar follows the size it shows.
        var resized = false
        for (screen, id) in displays where visibleFrames[id] != screen.visibleFrame {
            visibleFrames[id] = screen.visibleFrame
            resized = true
        }
        if resized { bars.values.forEach(configure) }
    }

    /// The Dock moves to a display when the pointer pushes against that display's Dock edge, and a
    /// resized Dock changes its display's visible frame. Either way, look at where it is and how it's
    /// set four times a second for two seconds, so the bars follow it straight away.
    private func watchDock() {
        dockWatchTicks = 0
        guard dockWatchTimer == nil else { return }
        appLog.debug("Watching the Dock for a move or a new size")
        dockWatchTimer = repeatingTimer(0.25, #selector(dockWatchTick(_:)))
    }

    @objc private func dockWatchTick(_ timer: Timer) {
        checkDockDisplay()
        refreshSettings()
        dockWatchTicks += 1
        if dockWatchTicks >= 8 {
            timer.invalidate()
            dockWatchTimer = nil
        }
    }

    @objc private func prefsTick(_ timer: Timer) {
        // A full-screen app that quits may take its Space away without a Space change being announced.
        if bars.values.contains(where: \.fullScreen) { checkFullScreen() }
        checkAppRequest()
        // While every bar is out of sight (a game hid the Dock, or each display shows a full-screen
        // app), there's nothing to keep current: the Dock's settings and badges wait until one shows.
        guard bars.values.contains(where: { !$0.isOutOfSight }) else { return }
        // Anything that moved the Dock without the pointer pushing an edge is caught here.
        checkDockDisplay()
        refreshPrefs(force: false)
        if ticks % 5 == 0 { restoreLostBars() }
    }

    private func refreshPrefs(force: Bool) {
        // Every 5 minutes, re-check every running app in case a change came without a notification.
        ticks += 1
        if ticks % 150 == 0 {
            running.resync()
            running.apps.forEach { windowKeeper.watch($0.pid) }
        }
        // Parsing the Dock's items is the costly part, so only do it when its plist has been rewritten,
        // when its settings (cheap to read) have changed, or every 20 s. The Dock's own changes can take
        // 15 s to reach the disk, and a new size shouldn't wait that long.
        var info = stat()
        let modified = stat(Self.dockPlist, &info) == 0 ? info.st_mtimespec.tv_sec * 1_000_000_000 + info.st_mtimespec.tv_nsec : 0
        guard force || modified != plistModified || ticks % 10 == 0 || settingsChanged else {
            rebuildTiles()
            return
        }
        plistModified = modified
        apply(DockPrefs.read())
    }

    /// Whether the Dock's settings (not its items) differ from what the bars show. Cheap to check.
    private var settingsChanged: Bool {
        DockPrefs.readSettings().withItems(of: prefs) != prefs
    }

    /// Picks up a new Dock size, position or other setting straight away.
    private func refreshSettings() {
        if settingsChanged { apply(DockPrefs.read()) }
    }

    private func apply(_ new: DockPrefs) {
        guard new != prefs else {
            rebuildTiles()
            return
        }
        let replace = new.orientation != prefs.orientation || new.autohide != prefs.autohide
        if new.withItems(of: prefs) != prefs {
            appLog.info("The Dock's settings changed: \(new.orientation.rawValue, privacy: .public), size \(Double(new.tileSize), privacy: .public)")
        }
        prefs = new
        rebuildTiles(force: true)
        if replace {
            dockDisplay = findDockDisplay()
            for bar in bars.values {
                bar.isDockDisplay = bar.displayID == dockDisplay
                configure(bar)
                bar.hideModeChanged()
            }
            updateWindowKeeper()
        }
    }

    @objc private func screensChanged(_ note: Notification) {
        refreshDisplays()
        dockDisplay = findDockDisplay()
        rebuildBars()
        checkFullScreen()
        updateActivity()
        // A resized Dock changes its display's visible frame as it goes, and may save its new size a
        // moment later: follow it now and keep looking for a couple of seconds.
        if barsCanShow {
            refreshSettings()
            watchDock()
        }
        // A display changing mode (a game switching resolution) can take a bar off every Space a
        // moment after this.
        for delay in [1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.restoreLostBars() }
            }
        }
    }

    // MARK: Full screen

    /// Entering or leaving a full-screen app switches that display's Space.
    @objc private func spaceChanged(_ note: Notification) {
        checkFullScreen()
        restoreLostBars()
        // In case the Space's type lags the notification while the full-screen animation runs.
        fullScreenRecheck?.invalidate()
        let timer = Timer(timeInterval: 0.6, target: self, selector: #selector(recheckFullScreen(_:)), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        fullScreenRecheck = timer
    }

    @objc private func recheckFullScreen(_ timer: Timer) {
        fullScreenRecheck = nil
        checkFullScreen()
    }

    /// The Dock doesn't show over a full-screen app, so neither does the bar on that app's display.
    private func checkFullScreen() {
        let fullScreenDisplays = Spaces.fullScreenDisplays()
        // "Main" stands for every display when displays don't have separate Spaces.
        let everywhere = fullScreenDisplays.contains("Main")
        for bar in bars.values {
            let fullScreen = everywhere || displayUUIDs[bar.displayID].map(fullScreenDisplays.contains) == true
            guard fullScreen != bar.fullScreen else { continue }
            appLog.info("Display \(bar.displayID, privacy: .public) \(fullScreen ? "is showing" : "stopped showing", privacy: .public) a full-screen app")
            bar.fullScreen = fullScreen
            bar.updateVisibility(.fade)
        }
    }

    /// The frontmost app can ask macOS to hide the Dock (a game in a borderless full-screen window
    /// does), or to have it auto-hide. The bars do as the Dock does.
    private func checkAppRequest() {
        let request = DockRequest(NSApp.currentSystemPresentationOptions)
        guard request != appRequest else { return }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "The frontmost app"
        let wants = request == .hide ? "hidden" : request == .autoHide ? "auto-hiding" : "back as usual"
        appLog.info("\(app, privacy: .public) wants the Dock \(wants, privacy: .public)")
        appRequest = request
        for bar in bars.values {
            bar.appRequest = request
            bar.hideModeChanged()
        }
    }

    private func restoreLostBars() {
        for bar in bars.values { bar.restoreIfLost() }
    }

    // MARK: Settings

    func hideModeChanged() {
        updateActivity()
        for bar in bars.values { bar.hideModeChanged() }
    }

    func showOnDockDisplayChanged() {
        for bar in bars.values {
            configure(bar)
            bar.updateVisibility(.fade)
        }
        updateActivity()
    }

    /// Starts or stops moving windows out from under the bars: only while some bar stays on screen,
    /// and with the setting and the permission.
    func updateWindowKeeper() {
        let mode = Settings.shared.hideMode
        let barsStay = mode == .never || (mode == .sameAsDock && !prefs.autohide)
        if Settings.shared.keepWindowsClear && Permissions.accessibilityAPIReady && barsCanShow && barsStay {
            windowKeeper.start(watching: running.apps)
        } else {
            windowKeeper.stop()
        }
    }

    /// Only "Hide When a Window Covers It" needs the window list, and only while a bar can show.
    private func updateCoverPolling() {
        if Settings.shared.hideMode == .whenCovered && barsCanShow {
            if coverTimer == nil { coverTimer = repeatingTimer(0.5, #selector(coverTick(_:))) }
            checkCovered()
        } else {
            coverTimer?.invalidate()
            coverTimer = nil
            for bar in bars.values { bar.covered = false }
        }
    }

    @objc private func coverTick(_ timer: Timer) {
        checkCovered()
    }

    private func checkCovered() {
        // Reading window bounds needs no permission (titles would).
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var windows: [NSRect] = []
        for window in list {
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != me,
                  (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width > 40, rect.height > 40 else { continue }
            // CG's origin is the top left of the main display; Cocoa's is its bottom left.
            windows.append(NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height))
        }
        for bar in bars.values {
            let barRect = bar.restingFrameOnScreen
            let covered = windows.contains { $0.intersects(barRect) }
            if covered != bar.covered {
                bar.covered = covered
                bar.updateVisibility(.slide)
            }
        }
    }

    // MARK: Pointer and apps

    /// The pointer is over a bar or an edge sensor (or a poll asked): let every bar update.
    func pointerMoved() {
        let point = NSEvent.mouseLocation
        for bar in bars.values { bar.pointerMoved(to: point) }
        if isPushingDockEdge(point) { watchDock() }
        updatePointerPolling()
    }

    /// The pointer is on the Dock's edge of a display that doesn't have the Dock.
    private func isPushingDockEdge(_ point: NSPoint) -> Bool {
        for (screen, id) in displays where id != dockDisplay {
            let f = screen.frame
            guard point.x >= f.minX, point.x <= f.maxX, point.y >= f.minY, point.y <= f.maxY else { continue }
            switch prefs.orientation {
            case .bottom: return point.y <= f.minY + 1
            case .left: return point.x <= f.minX + 1
            case .right: return point.x >= f.maxX - 1
            }
        }
        return false
    }

    /// Polls the pointer only while a bar needs it (see `BarController.needsPointerPolling`): at the
    /// display's refresh rate while it's over a bar, which isn't sent its moves, and twenty times a
    /// second otherwise. At all other times nothing runs.
    func updatePointerPolling() {
        let fast = bars.values.contains { $0.needsFastPointerPolling }
        let needed = fast || bars.values.contains { $0.needsPointerPolling }
        let interval = fast ? 1 / pointerRate : 1.0 / 20.0
        if needed, pointerTimer?.timeInterval != interval {
            pointerTimer?.invalidate()
            pointerTimer = repeatingTimer(interval, #selector(pointerTick(_:)))
        } else if !needed, let timer = pointerTimer {
            timer.invalidate()
            pointerTimer = nil
        }
    }

    /// The fastest display's refresh rate, from 60 up to 120 Hz.
    private var pointerRate: Double {
        Double(min(120, max(60, NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60)))
    }

    @objc private func pointerTick(_ timer: Timer) {
        pointerMoved()
    }

    private func app(in note: Notification) -> NSRunningApplication? {
        note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    }

    @objc private func appsChanged(_ note: Notification) {
        if let app = app(in: note) {
            running.update(app)
            if note.name == NSWorkspace.didTerminateApplicationNotification {
                windowKeeper.unwatch(app.processIdentifier)
            } else {
                watchWindows(of: app)
                if note.name == NSWorkspace.didActivateApplicationNotification { windowKeeper.snapshot(app.processIdentifier) }
            }
        }
        if note.name == NSWorkspace.didActivateApplicationNotification { checkAppRequest() }
        rebuildTiles()
    }

    @objc private func appWillLaunch(_ note: Notification) {
        guard let app = app(in: note) else { return }
        running.update(app)
        rebuildTiles()
        if prefs.animateLaunch, let id = tileID(for: app) { startBounce(id) }
    }

    @objc private func appDidLaunch(_ note: Notification) {
        guard let app = app(in: note) else { return }
        running.update(app)
        watchWindows(of: app)
        rebuildTiles()
        if let id = tileID(for: app) { stopBounce(id) }
    }

    private func watchWindows(of app: NSRunningApplication) {
        let pid = app.processIdentifier
        if running.apps.contains(where: { $0.pid == pid }) { windowKeeper.watch(pid) }
    }

    private func tileID(for app: NSRunningApplication) -> String? {
        if let tile = tiles.first(where: { $0.pid == app.processIdentifier }) { return tile.id }
        if let bundleID = app.bundleIdentifier, let tile = tiles.first(where: { $0.kind == .app && $0.bundleID == bundleID }) {
            return tile.id
        }
        if let path = app.bundleURL.map(normalizedPath),
           let tile = tiles.first(where: { $0.kind == .app && $0.url.map(normalizedPath) == path }) {
            return tile.id
        }
        return nil
    }

    private func startBounce(_ id: String) {
        for bar in bars.values { bar.view.startBounce(id) }
    }

    private func stopBounce(_ id: String) {
        for bar in bars.values { bar.view.stopBounce(id) }
    }

    // MARK: Actions

    /// A click: apps launch or come forward (and reopen a window if they have none), the rest open.
    /// A running app with several windows shows the window picker instead, beside `icon` (its frame on screen).
    func open(_ tile: Tile, from icon: NSRect? = nil) {
        switch tile.kind {
        case .app:
            guard let url = tile.url else { return }
            if Settings.shared.windowPickerEnabled, let icon, let pid = tile.pid,
               let app = NSRunningApplication(processIdentifier: pid), pickWindow?(app, icon, prefs.orientation) == true {
                return
            }
            let id = tile.id
            if !tile.isRunning && prefs.animateLaunch { startBounce(id) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
                guard let error else { return }
                Task { @MainActor in
                    appLog.error("Couldn't open \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    self.stopBounce(id)
                }
            }
        case .folder, .file, .url:
            if let url = tile.url { NSWorkspace.shared.open(url) }
        case .trash:
            NSWorkspace.shared.open(TileBuilder.trashURL)
        case .spacer, .smallSpacer, .separator:
            break
        }
    }

    func appMenu() -> NSMenu { makeAppMenu() }

    /// The Dock's own menu for the tile's icon when it can be read (see `DockMenuMirror`), or a
    /// shorter one of DeskKit's.
    func menu(for tile: Tile) -> NSMenu {
        if let entries = DockMenuMirror.entries(for: tile) {
            return DockMenuMirror.menu(from: entries, for: tile)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        @discardableResult
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = tile
            menu.addItem(item)
            return item
        }
        switch tile.kind {
        case .app:
            if let pid = tile.pid, let app = NSRunningApplication(processIdentifier: pid) {
                add(app.isHidden ? "Show" : "Hide", #selector(hideOrShow(_:)))
                menu.addItem(.separator())
                add("Show in Finder", #selector(showInFinder(_:)))
                if !tile.isFinder {
                    menu.addItem(.separator())
                    add("Quit", #selector(quit(_:)))
                    let forceQuit = add("Force Quit", #selector(forceQuit(_:)))
                    forceQuit.keyEquivalentModifierMask = .option
                    forceQuit.isAlternate = true
                }
            } else {
                add("Open", #selector(openItem(_:)))
                add("Show in Finder", #selector(showInFinder(_:)))
            }
        case .folder, .file:
            add("Open", #selector(openItem(_:)))
            add("Show in Finder", #selector(showInFinder(_:)))
        case .url, .trash:
            add("Open", #selector(openItem(_:)))
        case .spacer, .smallSpacer, .separator:
            break
        }
        return menu
    }

    private func runningApp(_ sender: NSMenuItem) -> NSRunningApplication? {
        guard let pid = (sender.representedObject as? Tile)?.pid else { return nil }
        return NSRunningApplication(processIdentifier: pid)
    }

    @objc private func hideOrShow(_ sender: NSMenuItem) {
        guard let app = runningApp(sender), let tile = sender.representedObject as? Tile else { return }
        if app.isHidden { open(tile) } else { app.hide() }
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let url = (sender.representedObject as? Tile)?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func quit(_ sender: NSMenuItem) {
        runningApp(sender)?.terminate()
    }

    @objc private func forceQuit(_ sender: NSMenuItem) {
        runningApp(sender)?.forceTerminate()
    }

    @objc private func openItem(_ sender: NSMenuItem) {
        if let tile = sender.representedObject as? Tile { open(tile) }
    }

    // MARK: Drops

    /// Apps take files they can open (or anything with Command held), the Trash takes anything.
    func dropOperation(for tile: Tile, urls: [URL], allowed: NSDragOperation) -> NSDragOperation {
        guard !urls.isEmpty else { return [] }
        switch tile.kind {
        case .trash:
            for operation in [NSDragOperation.delete, .move, .generic] where allowed.contains(operation) { return operation }
        case .app:
            guard let appURL = tile.url else { return [] }
            guard NSEvent.modifierFlags.contains(.command) || canOpen(urls, with: appURL, bundleID: tile.bundleID) else { return [] }
            for operation in [NSDragOperation.generic, .copy, .link] where allowed.contains(operation) { return operation }
        default:
            break
        }
        return []
    }

    private func canOpen(_ urls: [URL], with appURL: URL, bundleID: String?) -> Bool {
        let appPath = normalizedPath(appURL)
        let key = appPath + "\n" + urls.map(\.path).joined(separator: "\n")
        if let cached = openableCache[key] { return cached }
        let result = urls.allSatisfy { url in
            NSWorkspace.shared.urlsForApplications(toOpen: url).contains { candidate in
                normalizedPath(candidate) == appPath || (bundleID != nil && TileBuilder.bundleID(at: candidate) == bundleID)
            }
        }
        if openableCache.count > 200 { openableCache.removeAll() }
        openableCache[key] = result
        return result
    }

    func drop(_ urls: [URL], on tile: Tile) -> Bool {
        guard !urls.isEmpty else { return false }
        switch tile.kind {
        case .trash:
            NSWorkspace.shared.recycle(urls) { trashed, error in
                guard let error else { return }
                appLog.error("Asking Finder, as moving to the Trash failed: \(error.localizedDescription, privacy: .public)")
                FinderTrash.move(urls.filter { trashed[$0] == nil })
            }
            return true
        case .app:
            guard let appURL = tile.url else { return false }
            let id = tile.id
            if !tile.isRunning && prefs.animateLaunch { startBounce(id) }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { _, error in
                guard error != nil else { return }
                Task { @MainActor in self.stopBounce(id) }
            }
            return true
        default:
            return false
        }
    }
}
