import AppKit

/// A borderless panel that never becomes key or main, so clicking it never activates DeskKit.
final class BarPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit would nudge the panel off the menu bar's strip; the bar is placed exactly on purpose.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// One bar on one display: its panel, background and icon view, and whether it is shown.
@MainActor
final class BarController: NSObject {
    enum Transition { case fade, slide }

    let displayID: CGDirectDisplayID
    unowned let manager: BarManager
    private(set) var screen: NSScreen
    /// The screen's visible frame without its menu bar (see `NSScreen.usableFrame`), as of the last configure.
    private var visibleFrame = NSRect.zero
    let panel: BarPanel
    let view: BarView
    private let background: BarBackground
    private let sensor = EdgeSensor()
    private var prefs = DockPrefs()

    var isDockDisplay = false
    var covered = false
    /// The display is showing a full-screen app, where the Dock doesn't show either.
    var fullScreen = false
    /// What the frontmost app has asked of the Dock (a game in a borderless full-screen window hides it).
    var appRequest = DockRequest.none
    private var revealed = false
    private var revealTimer: Timer?
    private var lingerTimer: Timer?

    private var alpha: CGFloat = 0
    private var alphaTarget: CGFloat = 0
    private var slide: CGFloat = 1
    private var slideTarget: CGFloat = 1
    private var transitionDuration: CGFloat = 0.25
    private var animationTimer: Timer?
    private var lastFrame: CFTimeInterval = 0

    init(screen: NSScreen, manager: BarManager) {
        self.screen = screen
        self.displayID = screen.displayID
        self.manager = manager
        let frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        panel = BarPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        background = BarBackground(cornerRadius: 12)
        view = BarView(frame: frame)
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = background.wantsWindowShadow
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        // No .fullScreenAuxiliary, though macOS still shows this panel over full-screen apps; the
        // manager hides it there (see `fullScreen`).
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        panel.alphaValue = 0

        let content = NSView(frame: frame)
        view.autoresizingMask = [.width, .height]
        content.addSubview(background.view)
        content.addSubview(view)
        panel.contentView = content
        view.controller = self
        sensor.onPointer = { [unowned manager = self.manager] in manager.pointerMoved() }
    }

    func close() {
        animationTimer?.invalidate()
        revealTimer?.invalidate()
        lingerTimer?.invalidate()
        manager.label.hide(owner: displayID)
        sensor.close()
        panel.orderOut(nil)
        panel.close()
    }

    /// While the bar is hovered, revealed and about to hide again, or about to be revealed, the manager
    /// polls the pointer lightly, so leaving is noticed even when no event says so. A hidden bar beside
    /// the Dock polls too: a sensor there could keep the Dock itself from appearing.
    var needsPointerPolling: Bool {
        needsFastPointerPolling || revealTimer != nil || (autoHides && revealed) || (autoHides && isDockDisplay && alphaTarget == 0)
    }

    /// While the pointer is over the bar, it's followed at the display's refresh rate (magnification
    /// follows it), since the bar isn't sent its moves.
    var needsFastPointerPolling: Bool {
        view.pointerInside || view.isHovering || view.isPressing
    }

    /// The edge sensor stands in for a hidden bar on a display without the Dock. Not over a full-screen
    /// app, where it could keep the Dock itself from appearing at that edge.
    private func updateSensor() {
        guard autoHides && !isDockDisplay && alphaTarget == 0 && !fullScreen && appRequest != .hide else {
            sensor.hide()
            return
        }
        let f = screen.frame
        switch prefs.orientation {
        case .bottom: sensor.show(along: NSRect(x: f.minX, y: f.minY, width: f.width, height: 1))
        case .left: sensor.show(along: NSRect(x: f.minX, y: f.minY, width: 1, height: f.height))
        case .right: sensor.show(along: NSRect(x: f.maxX - 1, y: f.minY, width: 1, height: f.height))
        }
    }

    // MARK: Placement

    private var showsOnDockDisplay: Bool { isDockDisplay && Settings.shared.showOnDockDisplay }

    /// Sizes the panel tightly around the bar, plus room for magnified and bouncing icons. `dockTiles` are
    /// the tile sizes the real Dock can be showing on its own display, when that can be measured.
    func configure(screen: NSScreen, tiles: [Tile], icons: [String: NSImage], prefs: DockPrefs, dockTiles: Range<CGFloat>?) {
        self.screen = screen
        self.prefs = prefs
        visibleFrame = screen.usableFrame
        let orientation = prefs.orientation
        let vertical = orientation != .bottom
        // Beside the Dock on its own display; against the screen edge everywhere else.
        let edges = showsOnDockDisplay ? visibleFrame : screen.frame
        let usable = vertical ? visibleFrame.height : visibleFrame.width

        // The Dock's size as it shows, when its setting can't be it: it has shrunk its icons to fit its
        // display, or is being resized and hasn't saved its new size yet.
        var tile = prefs.tileSize
        if let dockTiles, !dockTiles.contains(tile) { tile = (dockTiles.lowerBound + dockTiles.upperBound) / 2 }
        // Shrink the icons further, as the Dock does, when the bar doesn't fit along this screen.
        let lengthPerPoint = BarMetrics(tile: 1).length(of: tiles)
        if lengthPerPoint * tile > usable - 8 { tile = max(16, (usable - 8) / lengthPerPoint) }
        let metrics = BarMetrics(tile: tile)
        let maxScale = prefs.magnification ? max(1, prefs.largeSize / tile) : 1

        // Centred in the visible area like the Dock, with the panel kept on its own screen so a
        // magnified end never spills onto a neighbouring display.
        let spare = maxScale > 1 ? (maxScale - 1) * metrics.magnifyRadius + metrics.pitch : 0
        let center = vertical ? visibleFrame.midY : visibleFrame.midX
        let lower = vertical ? screen.frame.minY : screen.frame.minX
        let upper = vertical ? screen.frame.maxY : screen.frame.maxX
        let along = min(metrics.length(of: tiles) + 2 * spare, upper - lower).rounded()
        let start = min(max((center - along / 2).rounded(), lower), upper - along)
        let across = (BarMetrics.edgeMargin + metrics.sidePadding + tile * maxScale * 1.5 + 8).rounded(.up)
        // In the view, `u` runs left to right for a bottom bar and top to bottom for a side bar.
        let frame: NSRect
        let barCenter: CGFloat
        let visibleRange: ClosedRange<CGFloat>
        switch orientation {
        case .bottom:
            frame = NSRect(x: start, y: edges.minY, width: along, height: across)
            barCenter = center - start
            visibleRange = (visibleFrame.minX - start)...(visibleFrame.maxX - start)
        case .left, .right:
            let x = orientation == .left ? edges.minX : edges.maxX - across
            frame = NSRect(x: x, y: start, width: across, height: along)
            barCenter = start + along - center
            visibleRange = (start + along - visibleFrame.maxY)...(start + along - visibleFrame.minY)
        }
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        background.cornerRadius = metrics.cornerRadius
        view.configure(tiles: tiles, icons: icons, metrics: metrics, orientation: orientation, maxScale: maxScale,
                       center: barCenter, visibleRange: visibleRange, prefs: prefs)
        applySlide()
        updateSensor()
    }

    /// The resting bar in screen coordinates.
    var restingFrameOnScreen: NSRect {
        view.restingBarRect.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
    }

    /// The strip windows should stay out of, for as long as this bar stays on screen: as deep as the
    /// Dock's own reserved space would be (the bar plus its gap from the edge).
    var keepClearStrip: WindowKeeper.Strip? {
        guard alphaTarget > 0, effectiveHideMode == .never, !(isDockDisplay && !Settings.shared.showOnDockDisplay) else {
            return nil
        }
        let edges = showsOnDockDisplay ? visibleFrame : screen.frame
        return WindowKeeper.Strip(orientation: prefs.orientation, edges: edges.inCGCoordinates,
                                  visible: visibleFrame.inCGCoordinates,
                                  reserve: BarMetrics.edgeMargin + view.metrics.thickness)
    }

    func barLayoutChanged() {
        background.setFrame(view.barRect)
        if panel.hasShadow && panel.isVisible { panel.invalidateShadow() }
        updateLabel()
    }

    // MARK: Showing and hiding

    private var effectiveHideMode: HideMode {
        // Like the Dock, whatever its own setting.
        if appRequest == .autoHide { return .always }
        let mode = Settings.shared.hideMode
        return mode == .sameAsDock ? (prefs.autohide ? .always : .never) : mode
    }

    private var autoHides: Bool {
        if isDockDisplay && !Settings.shared.showOnDockDisplay { return false }
        return effectiveHideMode == .whenCovered || effectiveHideMode == .always
    }

    /// Hidden for a reason the pointer can't change (the Dock's own display, a full-screen app, or an
    /// app that hid the Dock), so nothing about it needs keeping current until that changes.
    var isOutOfSight: Bool {
        (isDockDisplay && !Settings.shared.showOnDockDisplay) || fullScreen || appRequest == .hide
    }

    private var shouldShow: Bool {
        if isDockDisplay && !Settings.shared.showOnDockDisplay { return false }
        if fullScreen || appRequest == .hide { return false }
        switch effectiveHideMode {
        case .never, .sameAsDock: return true
        case .whenCovered: return !covered || revealed
        case .always: return revealed
        }
    }

    /// Fades (the Dock arriving or leaving) or slides (auto-hiding) the bar toward its target state.
    func updateVisibility(_ transition: Transition) {
        let show = shouldShow
        let target: CGFloat = show ? 1 : 0
        if target == alphaTarget && (!show || slideTarget == 1) { return }
        alphaTarget = target
        switch transition {
        case .slide:
            if show && alpha == 0 { slide = 0 }
            slideTarget = target
            transitionDuration = 0.25 * CGFloat(prefs.autohideTimeModifier)
        case .fade:
            if show { slide = 1 }
            slideTarget = slide
            transitionDuration = 0.25
        }
        applySlide()
        if show && !panel.isVisible { panel.orderFrontRegardless() }
        if !show {
            view.pointerMoved(to: nil)
            manager.label.hide(owner: displayID)
            if alpha == 0 { panel.orderOut(nil) }
        }
        updateSensor()
        manager.updatePointerPolling()
        startAnimating()
    }

    /// macOS can take a window off every Space while a display changes mode (a game switching
    /// resolution does it), which would leave a bar that should show off screen for good.
    func restoreIfLost() {
        guard alphaTarget > 0, Spaces.available, panel.windowNumber > 0,
              Spaces.windowsOnSomeSpace([CGWindowID(panel.windowNumber)]).isEmpty else { return }
        appLog.info("Display \(self.displayID, privacy: .public)'s bar had been taken off screen; putting it back")
        panel.orderFrontRegardless()
    }

    func hideModeChanged() {
        revealTimer?.invalidate()
        revealTimer = nil
        lingerTimer?.invalidate()
        lingerTimer = nil
        revealed = view.isHovering
        updateVisibility(.slide)
        pointerMoved(to: NSEvent.mouseLocation)
    }

    private func setRevealed(_ value: Bool) {
        revealTimer?.invalidate()
        revealTimer = nil
        lingerTimer?.invalidate()
        lingerTimer = nil
        guard revealed != value else { return }
        revealed = value
        updateVisibility(.slide)
    }

    @objc private func revealDelayEnded(_ timer: Timer) {
        revealTimer = nil
        setRevealed(true)
    }

    @objc private func lingerEnded(_ timer: Timer) {
        lingerTimer = nil
        if !view.isHovering && !view.menuOpen && !view.isPressing { setRevealed(false) }
    }

    private func oneShot(_ delay: TimeInterval, _ selector: Selector) -> Timer {
        let timer = Timer(timeInterval: delay, target: self, selector: selector, userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    // MARK: Pointer

    /// Called for every pointer move anywhere, with the pointer in screen coordinates.
    func pointerMoved(to point: NSPoint) {
        // Where the pointer really is wins over entering and leaving, which can go unreported.
        view.pointerInside = panel.isVisible && panel.frame.contains(point)
        let f = screen.frame
        let onScreen = point.x >= f.minX && point.x <= f.maxX && point.y >= f.minY && point.y <= f.maxY
        let atEdge: Bool
        switch prefs.orientation {
        case .bottom: atEdge = onScreen && point.y <= f.minY + 1
        case .left: atEdge = onScreen && point.x <= f.minX + 1
        case .right: atEdge = onScreen && point.x >= f.maxX - 1
        }
        if autoHides {
            if atEdge && !revealed && revealTimer == nil {
                let delay = Settings.shared.hideMode == .sameAsDock ? prefs.autohideDelay : 0
                if delay > 0 { revealTimer = oneShot(delay, #selector(revealDelayEnded(_:))) } else { setRevealed(true) }
            } else if !atEdge, let timer = revealTimer {
                timer.invalidate()
                revealTimer = nil
            }
        }

        // After any reveal above, so a pointer resting on the edge magnifies straight away.
        let usable = onScreen && alphaTarget > 0
        let over = view.pointerMoved(to: usable ? NSPoint(x: point.x - panel.frame.minX, y: point.y - panel.frame.minY) : nil)
        guard autoHides, revealed else { return }
        if over || atEdge || view.menuOpen || view.isPressing {
            lingerTimer?.invalidate()
            lingerTimer = nil
        } else if lingerTimer == nil {
            lingerTimer = oneShot(0.4, #selector(lingerEnded(_:)))
        }
    }

    func menuWillOpen() {
        manager.label.hide(owner: displayID)
        lingerTimer?.invalidate()
        lingerTimer = nil
    }

    func menuDidClose() {
        manager.pointerMoved()
    }

    private func updateLabel() {
        guard alphaTarget > 0, let (tile, anchor) = view.hoveredLabelAnchor() else {
            manager.label.hide(owner: displayID)
            return
        }
        let point = NSPoint(x: panel.frame.minX + anchor.x, y: panel.frame.minY + anchor.y)
        manager.label.show(tile.label, at: point, orientation: prefs.orientation, owner: displayID)
    }

    // MARK: Animation

    /// Runs a timer at the display's refresh rate (up to 120 Hz) only while something is moving or
    /// the layout changed, so the bar is redrawn at most once per frame however fast the mouse reports.
    func startAnimating() {
        guard animationTimer == nil else { return }
        lastFrame = CACurrentMediaTime()
        let rate = Double(min(120, max(30, screen.maximumFramesPerSecond)))
        let timer = Timer(timeInterval: 1 / rate, target: self, selector: #selector(animate(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    @objc private func animate(_ timer: Timer) {
        let now = CACurrentMediaTime()
        let dt = min(now - lastFrame, 1.0 / 20.0)
        lastFrame = now
        var running = view.step(now: now, dt: dt)
        let step = transitionDuration > 0 ? CGFloat(dt) / transitionDuration : 1
        if alpha != alphaTarget {
            alpha = approach(alpha, alphaTarget, step)
            panel.alphaValue = alpha
            if alpha == 0 && alphaTarget == 0 { panel.orderOut(nil) }
            running = running || alpha != alphaTarget
        }
        if slide != slideTarget {
            slide = approach(slide, slideTarget, step)
            applySlide()
            running = running || slide != slideTarget
        }
        // Last, so this frame shows the magnification, slide and bounce worked out above.
        if view.applyPendingLayout() { running = true }
        if !running {
            timer.invalidate()
            animationTimer = nil
        }
    }

    private func applySlide() {
        let eased = 1 - pow(1 - slide, 3)
        view.slideOffset = -(1 - eased) * (BarMetrics.edgeMargin + view.metrics.thickness + 6)
    }
}
