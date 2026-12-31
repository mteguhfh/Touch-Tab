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

    /// App that the system would select after `offset` App Switcher steps.
    /// Offset 0 is the current app, 1 the previously used one, and so on.
    func target(atOffset offset: Int) -> NSRunningApplication? {
        refresh()
        let visible = Self.pidsWithOnScreenWindows()
        let candidates = order
            .compactMap { NSRunningApplication(processIdentifier: $0) }
            .filter { !$0.isTerminated && visible.contains($0.processIdentifier) }
        guard !candidates.isEmpty else { return nil }
        let count = candidates.count
        let index = ((offset % count) + count) % count
        return candidates[index]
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

enum WindowCapture {
    private static var requestedAccess = false
    private static var cachedContent: (content: SCShareableContent, date: Date)?
    private static let contentLifetime: TimeInterval = 2

    /// Frontmost window of the app, scaled to fit `maxSize`.
    static func thumbnail(pid: pid_t, maxSize: CGSize) async -> CGImage? {
        guard ensureScreenRecordingAccess() else { return nil }
        guard let windowID = frontWindowID(pid: pid) else { return nil }
        if #available(macOS 14.0, *) {
            if let image = await screencaptureKitThumbnail(windowID: windowID, maxSize: maxSize) {
                return image
            }
        }
        return legacyThumbnail(windowID: windowID)
    }

    private static func ensureScreenRecordingAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if !requestedAccess {
            requestedAccess = true
            CGRequestScreenCaptureAccess()
        }
        return false
    }

    private static func frontWindowID(pid ownerPID: pid_t) -> CGWindowID? {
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
            return number
        }
        return nil
    }

    @available(macOS 14.0, *)
    private static func screencaptureKitThumbnail(windowID: CGWindowID, maxSize: CGSize) async -> CGImage? {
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

final class PreviewPanel: NSPanel {
    private let effectView = NSVisualEffectView()
    private let thumbnailView = NSImageView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    private static let contentSize = CGSize(width: 340, height: 268)
    private static let thumbnailSize = CGSize(width: 316, height: 200)

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: PreviewPanel.contentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none

        effectView.frame = NSRect(origin: .zero, size: PreviewPanel.contentSize)
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        effectView.autoresizingMask = [.width, .height]

        thumbnailView.frame = NSRect(x: 12, y: 56, width: 316, height: 200)
        thumbnailView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 10
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor

        iconView.frame = NSRect(x: 14, y: 12, width: 34, height: 34)

        nameLabel.frame = NSRect(x: 56, y: 28, width: 260, height: 18)
        nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        detailLabel.frame = NSRect(x: 56, y: 11, width: 260, height: 15)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor

        effectView.addSubview(thumbnailView)
        effectView.addSubview(iconView)
        effectView.addSubview(nameLabel)
        effectView.addSubview(detailLabel)
        contentView = effectView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present(app: NSRunningApplication, step: Int) {
        iconView.image = app.icon
        nameLabel.stringValue = app.localizedName ?? app.bundleIdentifier ?? "App"
        detailLabel.stringValue = app.bundleIdentifier ?? ""
        thumbnailView.image = nil
        setFrameOrigin(Self.origin(for: PreviewPanel.contentSize))
        orderFrontRegardless()
    }

    func updateThumbnail(_ image: CGImage) {
        thumbnailView.image = NSImage(cgImage: image, size: PreviewPanel.thumbnailSize)
    }

    private static func origin(for size: CGSize) -> NSPoint {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return .zero }
        return NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.minY + 90)
    }
}

// MARK: - Gesture driven preview

/// Shows the window of the app the system will select next while a swipe is
/// in progress.
final class PreviewController {
    static let shared = PreviewController()

    private var panel: PreviewPanel?
    private var step = 0
    private var isActive = false
    private var generation = 0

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
        let panel = self.panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            panel?.orderOut(nil)
        }
    }

    private func render() {
        let offset = step
        guard let target = MRUTracker.shared.target(atOffset: offset) else { return }
        let panel = ensurePanel()
        generation += 1
        let token = generation
        panel.present(app: target, step: offset)

        let pid = target.processIdentifier
        Task { [weak self] in
            guard let image = await WindowCapture.thumbnail(pid: pid, maxSize: CGSize(width: 316, height: 200)) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                self.panel?.updateThumbnail(image)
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
