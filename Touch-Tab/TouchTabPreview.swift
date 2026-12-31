import Cocoa
import ScreenCaptureKit

// MARK: - Most recently used apps

/// Keeps the list of regular (Dock) apps ordered like the system App Switcher:
/// frontmost first, then by last activation.
final class MRUTracker {
    static let shared = MRUTracker()

    private var order: [pid_t] = []

    private init() {
        let workspace = NSWorkspace.shared
        order = workspace.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { $0.processIdentifier }
        if let front = workspace.frontmostApplication?.processIdentifier {
            promote(front)
        }

        let center = workspace.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.promote(app.processIdentifier)
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                self?.sync(app)
            }
        }
    }

    /// Apps the App Switcher would cycle through, frontmost first.
    func candidates() -> [NSRunningApplication] {
        refresh()
        let visible = Self.pidsWithOnScreenWindows()
        return order
            .compactMap { NSRunningApplication(processIdentifier: $0) }
            .filter { !$0.isTerminated && visible.contains($0.processIdentifier) }
    }

    private func promote(_ pid: pid_t) {
        order.removeAll { $0 == pid }
        order.insert(pid, at: 0)
    }

    private func sync(_ app: NSRunningApplication) {
        if app.isTerminated || app.activationPolicy != .regular {
            order.removeAll { $0 == app.processIdentifier }
        } else if !order.contains(app.processIdentifier) {
            order.append(app.processIdentifier)
        }
    }

    private func refresh() {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map { $0.processIdentifier }
        var merged = order.filter { running.contains($0) }
        for pid in running where !merged.contains(pid) {
            merged.append(pid)
        }
        order = merged
    }

    private static func pidsWithOnScreenWindows() -> Set<pid_t> {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var pids = Set<pid_t>()
        for window in info where ((window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1) == 0 {
            if let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value {
                pids.insert(pid)
            }
        }
        return pids
    }
}

// MARK: - Window thumbnails

struct WindowShot {
    let image: CGImage
    let title: String?
}

enum WindowCapture {
    private static var requestedAccess = false
    private static var cachedContent: (content: SCShareableContent, date: Date)?
    private static let contentLifetime: TimeInterval = 2

    /// Frontmost window of the app, scaled to fit `maxSize`.
    static func thumbnail(pid: pid_t, maxSize: CGSize) async -> WindowShot? {
        guard ensureScreenRecordingAccess() else { return nil }
        guard let window = frontWindow(pid: pid) else { return nil }
        if #available(macOS 14.0, *) {
            if let image = await screenCaptureKitThumbnail(windowID: window.id, maxSize: maxSize) {
                return WindowShot(image: image, title: window.title)
            }
        }
        if let image = legacyThumbnail(windowID: window.id) {
            return WindowShot(image: image, title: window.title)
        }
        return nil
    }

    private static func ensureScreenRecordingAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if !requestedAccess {
            requestedAccess = true
            CGRequestScreenCaptureAccess()
        }
        return false
    }

    private static func frontWindow(pid ownerPID: pid_t) -> (id: CGWindowID, title: String?)? {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in info {
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            guard pid == ownerPID,
                  ((window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1) == 0,
                  let number = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDictionary = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  bounds.width > 80, bounds.height > 60
            else { continue }
            let title = window[kCGWindowName as String] as? String
            return (number, (title?.isEmpty ?? true) ? nil : title)
        }
        return nil
    }

    @available(macOS 14.0, *)
    private static func screenCaptureKitThumbnail(windowID: CGWindowID, maxSize: CGSize) async -> CGImage? {
        let content: SCShareableContent
        if let cached = cachedContent, Date().timeIntervalSince(cached.date) < contentLifetime {
            content = cached.content
        } else {
            guard let fresh = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
                return nil
            }
            cachedContent = (fresh, Date())
            content = fresh
        }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            cachedContent = nil
            return nil
        }
        let aspect = window.frame.width / max(window.frame.height, 1)
        let size = Self.fitted(aspect: aspect, maxSize: maxSize)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width * 2)
        configuration.height = Int(size.height * 2)
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let filter = SCContentFilter(desktopIndependentWindow: window)
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    private static func legacyThumbnail(windowID: CGWindowID) -> CGImage? {
        return CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, [.boundsIgnoreFraming, .nominalResolution])
    }

    private static func fitted(aspect: CGFloat, maxSize: CGSize) -> CGSize {
        guard aspect > 0 else { return maxSize }
        let width = maxSize.width
        let height = width / aspect
        if height <= maxSize.height {
            return CGSize(width: width, height: height)
        }
        return CGSize(width: maxSize.height * aspect, height: maxSize.height)
    }
}

// MARK: - Floating preview panel

/// Switcher HUD: a row of app icons with the selected one highlighted and,
/// directly above it, a card with that app's window thumbnail.
final class PreviewPanel: NSPanel {
    private enum Layout {
        static let cardWidth: CGFloat = 240
        static let cardHeight: CGFloat = 214
        static let headerHeight: CGFloat = 22
        static let footerHeight: CGFloat = 16
        static let padding: CGFloat = 10
        static let iconSize: CGFloat = 40
        static let labelHeight: CGFloat = 12
        static let slotWidth: CGFloat = 54
        static let slotGap: CGFloat = 6
        static let stripPadding: CGFloat = 8
        static let gap: CGFloat = 10
        static let hintHeight: CGFloat = 22
        static let hintGap: CGFloat = 5
        static var thumbSize: CGSize {
            CGSize(width: cardWidth - padding * 2, height: cardHeight - headerHeight - footerHeight - padding * 2)
        }
    }

    private let card = NSVisualEffectView()
    private let headerIcon = NSImageView()
    private let headerLabel = NSTextField(labelWithString: "")
    private let thumbnailView = NSImageView()
    private let footerLabel = NSTextField(labelWithString: "")
    private let strip = NSVisualEffectView()
    private let hint = NSVisualEffectView()
    private let hintLabel = NSTextField(labelWithString: "3-finger swipe")
    private var iconViews: [NSImageView] = []
    private var labelViews: [NSTextField] = []
    private var highlights: [NSView] = []
    private var selectedApp: NSRunningApplication?
    private var selectedIconCenterX: CGFloat = 0
    private var panelWidth: CGFloat = Layout.cardWidth

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Layout.cardWidth, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none

        configureContainer(card, radius: 14)
        configureContainer(strip, radius: 14)
        configureContainer(hint, radius: 10)

        headerIcon.imageScaling = .scaleProportionallyDown
        headerLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        headerLabel.textColor = .labelColor
        headerLabel.lineBreakMode = .byTruncatingTail

        thumbnailView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 8
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.borderWidth = 1.5
        thumbnailView.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.85).cgColor
        thumbnailView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor

        footerLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.alignment = .center
        footerLabel.lineBreakMode = .byTruncatingTail

        hintLabel.font = .systemFont(ofSize: 10, weight: .medium)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.alignment = .center

        card.addSubview(headerIcon)
        card.addSubview(headerLabel)
        card.addSubview(thumbnailView)
        card.addSubview(footerLabel)
        hint.addSubview(hintLabel)
        contentView?.addSubview(card)
        contentView?.addSubview(strip)
        contentView?.addSubview(hint)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private func configureContainer(_ view: NSVisualEffectView, radius: CGFloat) {
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.32).cgColor
    }

    /// Rebuilds the icon row, highlights `index` and lays everything out.
    func present(apps: [NSRunningApplication], index: Int) {
        rebuildIcons(apps: apps, selected: index)
        if index < apps.count {
            let app = apps[index]
            selectedApp = app
            headerIcon.image = app.icon
            headerLabel.stringValue = app.localizedName ?? app.bundleIdentifier ?? "App"
            thumbnailView.image = nil
            footerLabel.stringValue = app.localizedName ?? ""
        }
        placeLayout(iconCount: apps.count, selected: index)
        orderFrontRegardless()
    }

    func updateShot(_ shot: WindowShot, for app: NSRunningApplication) {
        guard selectedApp?.processIdentifier == app.processIdentifier else { return }
        thumbnailView.image = NSImage(cgImage: shot.image, size: Layout.thumbSize)
        footerLabel.stringValue = shot.title ?? (app.localizedName ?? "")
    }

    private func rebuildIcons(apps: [NSRunningApplication], selected: Int) {
        iconViews.forEach { $0.removeFromSuperview() }
        labelViews.forEach { $0.removeFromSuperview() }
        highlights.forEach { $0.removeFromSuperview() }
        iconViews.removeAll()
        labelViews.removeAll()
        highlights.removeAll()

        for (offset, app) in apps.enumerated() {
            let highlight = NSView()
            highlight.wantsLayer = true
            highlight.layer?.cornerRadius = 10
            highlight.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            if offset == selected {
                highlight.layer?.borderWidth = 1.5
                highlight.layer?.borderColor = NSColor.controlAccentColor.cgColor
                highlight.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
            }

            let icon = NSImageView()
            icon.image = app.icon
            icon.imageScaling = .scaleProportionallyUpOrDown

            let label = NSTextField(labelWithString: app.localizedName ?? "")
            label.font = .systemFont(ofSize: 9, weight: offset == selected ? .semibold : .regular)
            label.textColor = offset == selected ? .labelColor : .secondaryLabelColor
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail

            strip.addSubview(highlight)
            strip.addSubview(icon)
            strip.addSubview(label)
            highlights.append(highlight)
            iconViews.append(icon)
            labelViews.append(label)
        }
    }

    private func placeLayout(iconCount: Int, selected: Int) {
        guard let content = contentView else { return }
        let count = max(iconCount, 1)
        let slotsWidth = CGFloat(count) * Layout.slotWidth + CGFloat(count - 1) * Layout.slotGap
        let stripWidth = slotsWidth + Layout.stripPadding * 2
        let stripHeight = Layout.stripPadding * 2 + Layout.iconSize + 2 + Layout.labelHeight
        let hintWidth = hintLabel.intrinsicContentSize.width + 22
        let width = max(Layout.cardWidth, stripWidth, hintWidth)
        let height = Layout.cardHeight + Layout.gap + stripHeight + Layout.hintGap + Layout.hintHeight
        panelWidth = width

        let oldOrigin = frame.origin
        let sizeChanged = abs(frame.width - width) > 0.5 || abs(frame.height - height) > 0.5
        setContentSize(NSSize(width: width, height: height))
        if oldOrigin == .zero || sizeChanged {
            setFrameOrigin(origin(for: NSSize(width: width, height: height), keeping: oldOrigin, resized: sizeChanged))
        }

        var y: CGFloat = height

        // Card on top, centred over the selected icon.
        y -= Layout.cardHeight
        let stripX = (width - stripWidth) / 2
        let slotIndex = min(max(selected, 0), count - 1)
        let iconCenterX = stripX + Layout.stripPadding + CGFloat(slotIndex) * (Layout.slotWidth + Layout.slotGap) + Layout.slotWidth / 2
        selectedIconCenterX = iconCenterX
        let cardX = min(max(iconCenterX - Layout.cardWidth / 2, 0), max(width - Layout.cardWidth, 0))
        card.frame = NSRect(x: cardX, y: y, width: Layout.cardWidth, height: Layout.cardHeight)
        headerIcon.frame = NSRect(x: Layout.padding, y: Layout.cardHeight - Layout.headerHeight, width: 16, height: 16)
        headerLabel.frame = NSRect(x: Layout.padding + 22, y: Layout.cardHeight - Layout.headerHeight + 2, width: Layout.cardWidth - Layout.padding * 2 - 22, height: 15)
        thumbnailView.frame = NSRect(x: Layout.padding, y: Layout.footerHeight + Layout.padding, width: Layout.thumbSize.width, height: Layout.thumbSize.height)
        footerLabel.frame = NSRect(x: Layout.padding, y: 5, width: Layout.cardWidth - Layout.padding * 2, height: 13)

        // Icon strip.
        y -= Layout.gap + stripHeight
        strip.frame = NSRect(x: stripX, y: y, width: stripWidth, height: stripHeight)
        for (offset, icon) in iconViews.enumerated() {
            let x = Layout.stripPadding + CGFloat(offset) * (Layout.slotWidth + Layout.slotGap)
            let slot = NSRect(x: x, y: 4, width: Layout.slotWidth, height: stripHeight - 8)
            highlights[offset].frame = slot
            icon.frame = NSRect(x: x + (Layout.slotWidth - Layout.iconSize) / 2, y: Layout.stripPadding + Layout.labelHeight + 2, width: Layout.iconSize, height: Layout.iconSize)
            labelViews[offset].frame = NSRect(x: x + 1, y: Layout.stripPadding - 1, width: Layout.slotWidth - 2, height: Layout.labelHeight)
        }

        // Hint pill.
        y -= Layout.hintGap + Layout.hintHeight
        hint.frame = NSRect(x: (width - hintWidth) / 2, y: y, width: hintWidth, height: Layout.hintHeight)
        hintLabel.frame = NSRect(x: 0, y: 3, width: hintWidth, height: 16)
        _ = content
    }

    private func origin(for size: NSSize, keeping old: NSPoint, resized: Bool) -> NSPoint {
        if old != .zero && !resized { return old }
        let anchorX = old == .zero ? nil : old.x + (frame.width - size.width) / 2
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return .zero }
        return NSPoint(
            x: anchorX ?? visible.midX - size.width / 2,
            y: visible.midY - size.height / 2)
    }
}

// MARK: - Gesture driven preview

/// Shows the app the system would select next while a swipe is in progress and
/// activates that app when the gesture ends. No system Cmd-Tab keys are posted,
/// so the native App Switcher never appears.
final class PreviewController {
    static let shared = PreviewController()

    private var panel: PreviewPanel?
    private var step = 0
    private var isActive = false
    private var generation = 0
    private var targetApp: NSRunningApplication?

    func advance(_ delta: Int) {
        if !isActive {
            step = 0
            isActive = true
        }
        step += delta
        render()
    }

    func finish() {
        guard isActive else { return }
        isActive = false
        generation += 1
        let target = targetApp
        targetApp = nil
        DispatchQueue.main.async {
            if let target = target,
               target.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
                target.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            }
        }
        let panel = self.panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            panel?.orderOut(nil)
        }
    }

    private func render() {
        let apps = MRUTracker.shared.candidates()
        guard !apps.isEmpty else { return }
        let index = ((step % apps.count) + apps.count) % apps.count
        let app = apps[index]
        targetApp = app
        let panel = ensurePanel()
        generation += 1
        let token = generation
        panel.present(apps: apps, index: index)

        let pid = app.processIdentifier
        let maxSize = CGSize(width: 220, height: 156)
        Task { [weak self] in
            guard let shot = await WindowCapture.thumbnail(pid: pid, maxSize: maxSize) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                self.panel?.updateShot(shot, for: app)
            }
        }
    }

    private func ensurePanel() -> PreviewPanel {
        if let panel = panel { return panel }
        let panel = PreviewPanel()
        self.panel = panel
        return panel
    }
}
