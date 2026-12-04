import AppKit
import ApplicationServices
import UserNotifications

/// Forwards mouse-entered events from an `NSTrackingArea` on the chevron button to a closure.
final class HoverTracker: NSResponder {
    private let onEnter: () -> Void

    init(onEnter: @escaping () -> Void) {
        self.onEnter = onEnter
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) { onEnter() }
}

/// Owns the chevron and divider status items and implements collapse/expand, auto-hide,
/// hover expansion, ordering checks, display-change handling and the quick menu.
@MainActor
final class StatusBarController: NSObject {
    var onOpenSettings: (() -> Void)?
    var onOpenWelcome: (() -> Void)?

    private(set) var isCollapsed = false

    private let chevronItem: NSStatusItem
    private let dividerItem: NSStatusItem
    /// The divider's normal glyph, kept so it can be restored after a collapse.
    private var dividerImage: NSImage?
    private var expandedLength: CGFloat = 10

    // MARK: - Sizing

    /// How much of the bar the spacer may occupy, as the bar is laying it out right now.
    ///
    /// macOS 27 hosts every status item in MenuBarAgent and drops an item that does not
    /// fit inside the native status region instead of pushing its neighbours off the
    /// screen edge, so a spacer has to be sized to the region rather than simply made
    /// enormous. The two edges of that region are readable: the frontmost app's menus
    /// end where its menu bar items end, and our spacer ends where the items that must
    /// stay visible begin.
    private struct StatusRegion {
        /// Right edge of the divider itself, i.e. where the kept items start.
        var spacerRightEdge: CGFloat
        /// Right edge of the frontmost app's menus, i.e. where the region starts.
        var menuBarMaxX: CGFloat
        /// The notch gap, when the display has one.
        var notch: (left: CGRect, right: CGRect)?
        /// Space to leave for the bar's own overflow button.
        var reserve: CGFloat
    }

    /// The status items MenuBarAgent is drawing, in screen coordinates.
    private struct DrawnBar {
        var frames: [CGRect] = []
        var overflowWidth: CGFloat?

        /// Width of the widest drawn item. Our spacer is the only item that wide, so
        /// this doubles as "was the spacer refused?" — the item's own window frame
        /// cannot answer that on macOS 27, because it reports the private extras bar
        /// and its x stops tracking anything past roughly 200 pt.
        var widest: CGFloat? { frames.map(\.width).max() }

        /// The gap the bar leaves between two neighbouring items, read off the drawn
        /// frames instead of assumed.
        var spacing: CGFloat? {
            let sorted = frames.sorted { $0.minX < $1.minX }
            let limit = NSStatusBar.system.thickness * 2
            let gaps = zip(sorted, sorted.dropFirst())
                .map { $1.minX - $0.maxX }
                .filter { $0 > 0.5 && $0 < limit }
            return gaps.min()
        }
    }

    /// Reads the geometry for a collapse. Never cached: the frontmost app's menus decide
    /// how much of the bar is left for status items, so the answer changes per app.
    private func statusRegion() -> StatusRegion? {
        guard AXIsProcessTrusted(),
              // The divider's window describes the item only while it is narrow.
              dividerItem.length == expandedLength,
              let screen = chevronItem.button?.window?.screen ?? NSScreen.main,
              let spacerRightEdge = dividerItem.button?.window?.frame.maxX,
              let menuBarMaxX = applicationMenuMaxX(on: screen),
              spacerRightEdge > menuBarMaxX
        else { return nil }

        let bar = drawnBar()
        let spacing = bar.spacing ?? NSStatusBar.system.thickness / 3
        // The bar inserts its own overflow button («) when items overflow: one item
        // slot, plus the spacing it puts on either side of an item.
        let reserve = (bar.overflowWidth ?? NSStatusBar.system.thickness) + spacing * 2
        return StatusRegion(spacerRightEdge: spacerRightEdge,
                            menuBarMaxX: menuBarMaxX,
                            notch: notchAreas(of: screen),
                            reserve: reserve)
    }

    /// Longest spacer this layout can hold. This is the computation the sweep used to
    /// search for: everything left of the spacer overflows, so the spacer may run from
    /// the end of the app menus to its own right edge, less one overflow-button slot.
    private func concealingLength(for region: StatusRegion) -> CGFloat {
        func available(upTo edge: CGFloat) -> CGFloat {
            max(1, edge - region.menuBarMaxX - region.reserve)
        }
        guard let notch = region.notch else { return available(upTo: region.spacerRightEdge) }
        // Beside a notch, a spacer wider than the gap on this side is laid out on the
        // other side of it, so fill whichever side has more room rather than straddle it.
        guard region.spacerRightEdge >= notch.right.minX else {
            return available(upTo: min(region.spacerRightEdge, notch.left.maxX))
        }
        let rightGap = region.spacerRightEdge - notch.right.minX
        let leftSegment = available(upTo: notch.left.maxX)
        return leftSegment > rightGap ? leftSegment : max(1, rightGap - region.reserve)
    }

    /// Width used when the region cannot be read. Without Accessibility there is no
    /// observable signal at all — not the width of the region, and not whether a width
    /// was drawn — so this is the width that stayed inside the region in every measured
    /// layout: 240 pt on a 1280 pt wide screen, where 41% of the bar was app menus (the
    /// widest measured) and the chevron sat at 62%.
    private func fallbackConcealingLength() -> CGFloat {
        let screen = chevronItem.button?.window?.screen ?? NSScreen.main
        return ((screen?.frame.width ?? 1440) * 0.1875).rounded()
    }

    /// Right edge of the frontmost app's menus, read from the menu bar itself: hit test
    /// the top-left corner of the display, then take the furthest enabled menu bar item.
    private func applicationMenuMaxX(on screen: NSScreen) -> CGFloat? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),
                                               Float(bounds.minX + 2),
                                               Float(bounds.minY + 2),
                                               &element) == .success,
              let menuBar = element,
              attribute(menuBar, kAXRoleAttribute) as? String == kAXMenuBarRole as String,
              let items = attribute(menuBar, kAXChildrenAttribute) as? [AXUIElement]
        else { return nil }

        var maxX: CGFloat?
        for item in items where attribute(item, kAXEnabledAttribute) as? Bool != false {
            guard let frame = frame(of: item) else { continue }
            maxX = max(maxX ?? frame.maxX, frame.maxX)
        }
        return maxX
    }

    /// One AX group per status item the bar is actually drawing. A refused item has no
    /// group, which is the only public signal that the bar dropped it.
    private func drawnBar() -> DrawnBar {
        guard AXIsProcessTrusted(),
              let agent = NSWorkspace.shared.runningApplications.first(where: {
                  $0.bundleIdentifier == "com.apple.MenuBarAgent" || $0.localizedName == "MenuBarAgent"
              })
        else { return DrawnBar() }

        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return DrawnBar() }

        var bar = DrawnBar()
        for window in windows {
            guard let children = attribute(window, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            for child in children {
                guard let frame = frame(of: child), frame.width > 0 else { continue }
                bar.frames.append(frame)
                if attribute(child, kAXIdentifierAttribute) as? String == "menu-bar-overflow-indicator" {
                    bar.overflowWidth = frame.width
                }
            }
        }
        return bar
    }

    private func notchAreas(of screen: NSScreen) -> (left: CGRect, right: CGRect)? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea else { return nil }
        return (left, right)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let position = point(of: element, kAXPositionAttribute),
              let size = size(of: element, kAXSizeAttribute) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func point(of element: AXUIElement, _ name: String) -> CGPoint? {
        guard let raw = attribute(element, name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(raw as! AXValue, .cgPoint, &point) ? point : nil
    }

    private func size(of element: AXUIElement, _ name: String) -> CGSize? {
        guard let raw = attribute(element, name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(raw as! AXValue, .cgSize, &size) ? size : nil
    }

    private func blankSpacer() {
        dividerItem.button?.image = nil
        dividerItem.button?.title = ""
        dividerItem.button?.isEnabled = false
    }

    private func restoreSpacer() {
        dividerItem.button?.isEnabled = true
        if let dividerImage {
            dividerItem.button?.image = dividerImage
            dividerItem.button?.imagePosition = .imageOnly
        }
    }

    /// Smallest width the bar has refused. Cleared when the frontmost app changes,
    /// because a different app's menus give the status area a different width.
    private var rejectedAbove: CGFloat?

    /// Registers this exact binary with TCC and asks for Accessibility if it is
    /// missing. Without this, a rebuilt ad-hoc binary never matches the row the user
    /// toggled earlier, and trust silently stays false.
    private func requestAccessibilityIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Sizes the spacer for the app that is in front right now, then checks it once.
    /// Only the largest width the bar still draws pushes every icon left of the
    /// divider into the system overflow.
    private func applySpacer() {
        let region = statusRegion()
        var length = region.map(concealingLength(for:)) ?? fallbackConcealingLength()
        if let ceiling = rejectedAbove {
            // Don't spend a toggle asking again for a width this app already refused.
            length = min(length, max(1, ceiling - (region?.reserve ?? 0)))
        }
        if dividerItem.length != length { dividerItem.length = length }
        guard let region else { return }
        verifySpacer(length, region: region)
    }

    /// One confirmation that the bar drew the width we computed. A refusal is believed
    /// only once it survives a second look: on a busy machine the bar may not have laid
    /// out yet.
    private func verifySpacer(_ length: CGFloat, region: StatusRegion) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isCollapsed, self.dividerItem.length == length,
                      let widest = self.drawnBar().widest, widest < length else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.isCollapsed, self.dividerItem.length == length,
                              let widest = self.drawnBar().widest, widest < length else { return }
                        self.settleRejected(length, reserve: region.reserve)
                    }
                }
            }
        }
    }

    /// Gives back the slot the computation reserved for the overflow button after the
    /// bar refuses a width. The step is that slot rather than a tuned number, and the
    /// result is not verified again: it is narrower than a width the bar just refused,
    /// so re-checking it could only oscillate.
    private func settleRejected(_ length: CGFloat, reserve: CGFloat) {
        rejectedAbove = length
        let shorter = max(1, length - reserve)
        if dividerItem.length != shorter { dividerItem.length = shorter }
    }

    private var autoHideTimer: Timer?
    private var hoverTracker: HoverTracker?
    private var observers: [NSObjectProtocol] = []
    private var lastSettings: SettingsSnapshot?
    private var didWarnNoSpace = false

    /// The subset of preferences the controller reacts to; compared to skip unrelated defaults writes.
    private struct SettingsSnapshot: Equatable {
        var style: String
        var keyCode: Int
        var modifiers: Int
        var hideChevron: Bool

        static func current() -> SettingsSnapshot {
            let d = UserDefaults.standard
            return SettingsSnapshot(style: d.string(forKey: Prefs.dividerStyle) ?? DividerStyle.line.rawValue,
                                    keyCode: d.integer(forKey: Prefs.hotKeyCode),
                                    modifiers: d.integer(forKey: Prefs.hotKeyModifiers),
                                    hideChevron: d.bool(forKey: Prefs.hideChevronWhenExpanded))
        }
    }

    override init() {
        // Items created later sit further left, so the divider ends up left of the chevron by default.
        chevronItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        dividerItem = NSStatusBar.system.statusItem(withLength: 10)
        super.init()
        chevronItem.autosaveName = "MenuBarCollapse.chevron"
        dividerItem.autosaveName = "MenuBarCollapse.divider"
        chevronItem.behavior = []
        dividerItem.behavior = []
        configureButtons()
        requestAccessibilityIfNeeded()
        applySettings()
        HotKeyManager.shared.onPress = { [weak self] in self?.toggle() }
        installObservers()
        updateChevronImage()
    }

    // MARK: - Public actions

    func toggle() {
        isCollapsed ? expand() : collapse(userInitiated: true)
    }

    /// Pushes everything left of the divider off-screen by making the divider enormous.
    func collapse(userInitiated: Bool = false) {
        guard !isCollapsed else { return }
        guard isOrderedCorrectly else {
            // Collapsing now would hide the chevron itself; surface the warning instead.
            if userInitiated {
                NSSound.beep()
                showMenu()
            }
            return
        }
        autoHideTimer?.invalidate()
        isCollapsed = true
        chevronItem.isVisible = true
        blankSpacer()
        applySpacer()
        updateChevronImage()
    }

    /// Restores the divider to its normal width so hidden icons reappear, then restarts auto-hide.
    func expand() {
        if isCollapsed {
            isCollapsed = false
            restoreSpacer()
            dividerItem.length = expandedLength
            if UserDefaults.standard.bool(forKey: Prefs.hideChevronWhenExpanded) {
                chevronItem.isVisible = false
            }
            updateChevronImage()
        }
        scheduleAutoHide()
    }

    /// Called shortly after launch once the status items have been laid out.
    func collapseAfterLaunch() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                self?.collapse()
                self?.checkVisibility()
            }
        }
    }

    /// Ensures icons are visible again when the app quits.
    func restoreForQuit() {
        autoHideTimer?.invalidate()
        restoreSpacer()
        dividerItem.length = expandedLength
        chevronItem.isVisible = true
        isCollapsed = false
    }

    // MARK: - Setup

    private func configureButtons() {
        if let button = chevronItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "MenuBarCollapse — click to hide/show icons, Option-click for menu"
            let tracker = HoverTracker { [weak self] in self?.hoverEntered() }
            button.addTrackingArea(NSTrackingArea(rect: .zero,
                                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                  owner: tracker, userInfo: nil))
            hoverTracker = tracker
        }
        if let button = dividerItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
            button.toolTip = "MenuBarCollapse divider — ⌘-drag icons to the left of this to make them hideable"
        }
    }

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySettings() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rejectedAbove = nil }
        })
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.recalculateAfterDisplayChange() }
            }
        })
    }

    /// Re-applies divider style, hotkey and chevron visibility when the relevant preferences change.
    private func applySettings() {
        let settings = SettingsSnapshot.current()
        guard settings != lastSettings else { return }
        let previous = lastSettings
        lastSettings = settings

        if previous?.style != settings.style {
            applyDividerStyle(DividerStyle(rawValue: settings.style) ?? .line)
        }
        if previous?.keyCode != settings.keyCode || previous?.modifiers != settings.modifiers {
            HotKeyManager.shared.registerFromDefaults()
        }
        if previous?.hideChevron != settings.hideChevron, !isCollapsed {
            chevronItem.isVisible = !settings.hideChevron
        }
    }

    private func applyDividerStyle(_ style: DividerStyle) {
        let size = style == .line ? NSSize(width: 2, height: 14) : NSSize(width: 6, height: 6)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            if style == .line {
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            } else {
                NSBezierPath(ovalIn: rect).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Divider"
        dividerImage = image
        expandedLength = style == .line ? 10 : 14
        if !isCollapsed {
            dividerItem.button?.image = image
            dividerItem.length = expandedLength
        }
    }

    private func updateChevronImage() {
        let name = isCollapsed ? "chevron.right" : "chevron.left"
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: isCollapsed ? "Show hidden icons" : "Hide icons")?
            .withSymbolConfiguration(config)
        image?.isTemplate = true
        chevronItem.button?.image = image
    }

    // MARK: - Events

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.option) == true {
            showMenu()
        } else {
            toggle()
        }
    }

    private func hoverEntered() {
        guard isCollapsed, UserDefaults.standard.bool(forKey: Prefs.expandOnHover) else { return }
        expand()
    }

    private func scheduleAutoHide() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        let delay = UserDefaults.standard.double(forKey: Prefs.autoHideDelay)
        guard delay > 0 else { return }
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.collapse() }
        }
    }

    private func recalculateAfterDisplayChange() {
        if isCollapsed {
            if isOrderedCorrectly {
                applySpacer()
            } else {
                expand()
            }
        }
        checkVisibility()
    }

    // MARK: - Ordering & visibility

    /// True when the divider sits to the left of the chevron (compared in screen coordinates).
    var isOrderedCorrectly: Bool {
        guard chevronItem.isVisible,
              let divider = dividerItem.button?.window?.frame,
              let chevron = chevronItem.button?.window?.frame else { return true }
        return divider.maxX <= chevron.minX + 1
    }

    private func isOnScreen(_ item: NSStatusItem) -> Bool {
        guard let window = item.button?.window, window.isVisible else { return false }
        return NSScreen.screens.contains { $0.frame.intersects(window.frame) }
    }

    /// Detects when macOS had no room for our items (crowded bar) and tells the user.
    private func checkVisibility() {
        guard chevronItem.isVisible, !isOnScreen(chevronItem) else { return }
        if isCollapsed { expand() } // Never leave the user without a way back.
        guard !isOnScreen(chevronItem), !isOnScreen(dividerItem), !didWarnNoSpace else { return }
        didWarnNoSpace = true
        notifyNoSpace()
    }

    private func notifyNoSpace() {
        let title = "MenuBarCollapse is hidden"
        let body = "The menu bar is too crowded to show the MenuBarCollapse icons. Quit or remove a few other menu bar apps."
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            DispatchQueue.main.async {
                guard granted else {
                    let alert = NSAlert()
                    alert.messageText = title
                    alert.informativeText = body
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "no-space", content: content, trigger: nil))
            }
        }
    }

    // MARK: - Menu

    private func showMenu() {
        let item = chevronItem.isVisible ? chevronItem : dividerItem
        item.menu = buildMenu()
        item.button?.performClick(nil)
        item.menu = nil
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        if !isOrderedCorrectly {
            let warning = NSMenuItem(title: "⚠️ Move the divider to the left of the chevron", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
            menu.addItem(.separator())
        }
        menu.addItem(makeItem(isCollapsed ? "Show Hidden Icons" : "Hide Icons", #selector(menuToggle)))
        menu.addItem(.separator())

        let help = NSMenuItem(title: "How to Hide Icons", action: nil, keyEquivalent: "")
        let helpMenu = NSMenu()
        for line in ["Hold ⌘ and drag icons left of the divider.",
                     "Icons left of the divider hide on collapse.",
                     "Icons right of the chevron always stay visible."] {
            let entry = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            entry.isEnabled = false
            helpMenu.addItem(entry)
        }
        helpMenu.addItem(.separator())
        helpMenu.addItem(makeItem("Show Welcome Guide…", #selector(menuWelcome)))
        help.submenu = helpMenu
        menu.addItem(help)

        // Honest scope: listing items requires Screen Recording / private APIs, which we avoid.
        let notch = NSMenuItem(title: "Items Behind the Notch", action: nil, keyEquivalent: "")
        let notchMenu = NSMenu()
        for line in ["Nothing to list — MenuBarCollapse can't see other apps' icons.",
                     "On notch displays, keep fewer icons right of the divider."] {
            let entry = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            entry.isEnabled = false
            notchMenu.addItem(entry)
        }
        notch.submenu = notchMenu
        menu.addItem(notch)

        menu.addItem(makeItem("Settings…", #selector(menuSettings), key: ","))
        menu.addItem(makeItem("Support / Donate ❤️", #selector(menuDonate)))
        menu.addItem(.separator())
        menu.addItem(makeItem("Quit MenuBarCollapse", #selector(menuQuit), key: "q"))
        return menu
    }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func menuToggle() { toggle() }
    @objc private func menuSettings() { onOpenSettings?() }
    @objc private func menuWelcome() { onOpenWelcome?() }
    @objc private func menuQuit() { NSApp.terminate(nil) }
    @objc private func menuDonate() {
        NSWorkspace.shared.open(URL(string: "https://ko-fi.com/leodavidai")!)
    }
}
