import Cocoa
import Foundation
import ServiceManagement
#if canImport(Sparkle)
import Sparkle
#endif

enum UpdateState: Equatable {
    case idle
    case checking
    case available(version: String, url: URL?)
    case downloading
    case installing
    case error(String)
}

final class StatusBarContentView: NSView {
    struct Segment: Equatable {
        let title: String
        let item: ActiveItem?
        let completed: Bool
        let updated: Bool
        let opensCodex: Bool
        let opensMenu: Bool
    }

    private var icon: NSImage?
    private(set) var segments: [Segment] = []
    private var font = NSFont.menuBarFont(ofSize: 12)
    var onSegmentClick: ((ActiveItem) -> Void)?
    var onOpenCodexClick: (() -> Void)?
    var onMenuClick: (() -> Void)?
    var onConversationMenuClick: (() -> Void)?
    private var showsUpdateBadge = false

    private var textRects: [NSRect] = []
    private var contentWidth: CGFloat = 28
    private let iconSize = NSSize(width: 18, height: 18)
    private let horizontalPadding: CGFloat = 5
    private let iconTextGap: CGFloat = 4
    private let segmentGap: CGFloat = 7
    private let dividerWidth: CGFloat = 1
    private let height: CGFloat = 22

    override var intrinsicContentSize: NSSize {
        NSSize(width: contentWidth, height: height)
    }

    func configure(icon: NSImage?, segments: [Segment], font: NSFont, showsUpdateBadge: Bool) {
        if self.icon != nil, self.segments == segments, self.font == font {
            updateIcon(icon, showsUpdateBadge: showsUpdateBadge)
            return
        }
        self.icon = icon
        self.segments = segments
        self.font = font
        self.showsUpdateBadge = showsUpdateBadge
        var x = horizontalPadding + iconSize.width
        if !segments.isEmpty { x += iconTextGap }
        textRects.removeAll(keepingCapacity: true)
        for (index, segment) in segments.enumerated() {
            if index > 0 { x += dividerWidth + segmentGap }
            let size = (segment.title as NSString).size(withAttributes: [.font: font])
            let rect = NSRect(x: x, y: (height - ceil(size.height)) / 2,
                              width: ceil(size.width), height: ceil(size.height))
            textRects.append(rect)
            x = rect.maxX + segmentGap
        }
        if contentWidth != x + horizontalPadding {
            contentWidth = x + horizontalPadding
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    func updateIcon(_ icon: NSImage?, showsUpdateBadge: Bool) {
        guard self.icon !== icon || self.showsUpdateBadge || showsUpdateBadge else { return }
        self.icon = icon
        self.showsUpdateBadge = showsUpdateBadge
        setNeedsDisplay(iconDrawRect().insetBy(dx: -3, dy: -3))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        if let icon {
            icon.draw(in: iconDrawRect())
            drawUpdateBadgeIfNeeded()
        }
        guard let first = textRects.first, dirtyRect.maxX >= first.minX else { return }
        for (index, segment) in segments.enumerated() {
            let rect = textRects[index]
            if index > 0 {
                NSColor.separatorColor.withAlphaComponent(0.9).setFill()
                NSRect(x: rect.minX - dividerWidth - segmentGap, y: (height - 14) / 2,
                       width: dividerWidth, height: 14).fill()
            }

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: segment.updated ? NSColor.systemBlue : (segment.completed ? NSColor.systemGreen : NSColor.labelColor)
            ]
            (segment.title as NSString).draw(in: rect, withAttributes: attributes)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            onMenuClick?()
            return
        }

        let point = convert(event.locationInWindow, from: nil)
        if iconContains(point) {
            onMenuClick?()
            return
        }

        if let index = textRects.firstIndex(where: { $0.insetBy(dx: -segmentGap / 2, dy: -4).contains(point) }) {
            let segment = segments[index]
            if let item = segment.item {
                onSegmentClick?(item)
            } else if segment.opensCodex {
                onOpenCodexClick?()
            } else if segment.opensMenu {
                onConversationMenuClick?()
            }
            return
        }

        onMenuClick?()
    }

    override func rightMouseUp(with event: NSEvent) {
        onMenuClick?()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    private func iconDrawRect() -> NSRect {
        NSRect(
            x: horizontalPadding,
            y: (bounds.height - iconSize.height) / 2,
            width: iconSize.width,
            height: iconSize.height
        )
    }

    private func drawUpdateBadgeIfNeeded() {
        guard showsUpdateBadge else { return }
        let rect = iconDrawRect()
        let pulse = (sin(Date().timeIntervalSinceReferenceDate * 4.0) + 1) / 2
        let alpha = 0.55 + 0.35 * pulse
        let badge = NSRect(x: rect.maxX - 4, y: rect.maxY - 5, width: 6, height: 6)
        NSColor.systemBlue.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: badge).fill()
    }

    func iconContains(_ point: NSPoint) -> Bool {
        iconDrawRect().insetBy(dx: -4, dy: -4).contains(point)
    }
}

final class CodexStatusController: NSObject, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let statusBarView = StatusBarContentView(frame: NSRect(x: 0, y: 0, width: 26, height: 22))
    private let statusMenu = NSMenu()
    private let conversationMenu = NSMenu()
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let repositoryURL = URL(string: "https://github.com/salkts/codex-status")!
    private let pollInterval: TimeInterval = 2.5
    private let displayInterval: TimeInterval = 1.0
    private let animationInterval: TimeInterval = 1.0 / 12.0
    private let textFont = NSFont.menuBarFont(ofSize: 12)
    private let activeColor = NSColor.systemGreen
    private let recentColor = NSColor.systemBlue
    private let defaults = UserDefaults.standard
    private let stateQueue = DispatchQueue(label: "codex-status.state", qos: .utility)
    private let animationStartedAt = Date()
    private var refreshInFlight = false
    private var pendingRefresh = false
    private var refreshScheduled = false
    private var cachedCodexRunning = false
    private var lastCodexProcessCheck = Date.distantPast
    private var settingsWindow: NSWindow?
    private var lastRenderedIconKey = ""
    private var cachedStatusIcon: NSImage?
    private var cachedStatusIcons: [String: NSImage] = [:]
    private lazy var source = ActivitySource(
        root: home.appendingPathComponent(".codex", isDirectory: true),
        queue: stateQueue, defaults: defaults, onChange: { [weak self] in self?.refreshSoon() }
    )
    private lazy var ledger = UsageLedger(url: usageStoreURL)
    private var lastUsageError: String?
    private var usageSnapshot: UsageStore?
    private var lastStats: UsageStats?
    private var dismissed: [String: Date] = [:]
    private var updateState: UpdateState = .idle
    private var updateInstalledNoticeUntil: Date?
    private var updateCheckInFlight = false
    private var lastUpdateCheck = Date.distantPast
#if canImport(Sparkle)
    private var updaterController: SPUStandardUpdaterController?
    private var autoUpdateTestPending = false
    private var installRequestedFromMenu = false
#endif
    private lazy var templateLogo = Bundle.main.path(forResource: "codexTemplate", ofType: "png").flatMap(NSImage.init(contentsOfFile:))
    private lazy var startupLogo = Bundle.main.path(forResource: "codexStartupLogo", ofType: "png").flatMap(NSImage.init(contentsOfFile:))
    private lazy var outlineLogo = Bundle.main.path(forResource: "codexOutlineLogo", ofType: "svg").flatMap(NSImage.init(contentsOfFile:))

    private enum IconStyle: String {
        case outline
        case solid
        case codex
    }

    private var maxMenuBarChats: Int {
        get {
            let value = defaults.integer(forKey: "maxMenuBarChats")
            return value > 0 ? value : 4
        }
        set {
            defaults.set(max(1, min(12, newValue)), forKey: "maxMenuBarChats")
            render()
        }
    }

    private var shimmerCycleSeconds: TimeInterval {
        get {
            let value = defaults.double(forKey: "shimmerCycleSeconds")
            if value > 0 {
                return value
            }

            return 2.5
        }
        set {
            defaults.set(max(1.5, min(6.0, newValue)), forKey: "shimmerCycleSeconds")
            cachedStatusIcons.removeAll(keepingCapacity: true)
            render()
        }
    }

    private var iconStyle: IconStyle {
        get {
            let raw = defaults.string(forKey: "iconStyle") ?? ""
            return IconStyle(rawValue: raw) ?? .outline
        }
        set {
            defaults.set(newValue.rawValue, forKey: "iconStyle")
            render()
        }
    }

    private var showTimerStrip: Bool {
        get {
            guard defaults.object(forKey: "showTimerStrip") != nil else { return true }
            return defaults.bool(forKey: "showTimerStrip")
        }
        set {
            defaults.set(newValue, forKey: "showTimerStrip")
            render()
        }
    }

    private var launchAtLogin: Bool {
        get {
            if #available(macOS 13.0, *) {
                return SMAppService.mainApp.status == .enabled
            }
            return defaults.bool(forKey: "launchAtLogin")
        }
        set {
            defaults.set(newValue, forKey: "launchAtLogin")
            if #available(macOS 13.0, *) {
                do {
                    if newValue {
                        if SMAppService.mainApp.status != .enabled {
                            try SMAppService.mainApp.register()
                        }
                    } else if SMAppService.mainApp.status == .enabled {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    NSLog("Codex Status launch-at-login update failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private var debugLoggingEnabled: Bool {
        defaults.bool(forKey: "debugLogging")
    }

    private var usageWindow: UsageWindow {
        get {
            UsageWindow(rawValue: defaults.string(forKey: "usageWindow") ?? "") ?? .thirtyDays
        }
        set {
            defaults.set(newValue.rawValue, forKey: "usageWindow")
        }
    }

    private var usageSourceFilter: UsageSourceFilter {
        get {
            UsageSourceFilter(rawValue: defaults.string(forKey: "usageSourceFilter") ?? "") ?? .all
        }
        set {
            defaults.set(newValue.rawValue, forKey: "usageSourceFilter")
        }
    }

    private var timer: Timer?
    private var displayTimer: Timer?
    private var animationTimer: Timer?
    private var updateTimer: Timer?
    private var snapshot = StatusSnapshot(kind: .idle)

    private var debugPath: String {
        home.appendingPathComponent(".codex/statusbar/codex-status-debug.json").path
    }

    private var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? home.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Codex Status", isDirectory: true)
    }

    private var usageStoreURL: URL {
        applicationSupportDirectory.appendingPathComponent("usage-store.json")
    }

    override init() {
        super.init()
        NSApp.setActivationPolicy(.accessory)

        statusMenu.delegate = self
        statusBarView.onMenuClick = { [weak self] in self?.showStatusMenu() }
        statusBarView.onOpenCodexClick = { [weak self] in self?.openCodex() }
        statusBarView.onConversationMenuClick = { [weak self] in self?.showConversationMenu() }
        statusBarView.onSegmentClick = { [weak self] item in self?.openItem(item) }
        statusItem.view = statusBarView

        configureUpdater()
        consumeInstalledUpdateMarker()
        render()
#if !UPDATE_TEST
        startActivityTracking()
#endif
        checkForUpdatesIfNeeded(force: false)
        scheduleMidnightUpdateCheck()

#if canImport(Sparkle)
        if Bundle.main.object(forInfoDictionaryKey: "CodexStatusAutoUpdateTest") as? Bool == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                if self.updateCheckInFlight {
                    self.autoUpdateTestPending = true
                } else {
                    self.installAvailableUpdate()
                }
            }
        }
#endif
    }

    private func startActivityTracking() {
        defaults.removeObject(forKey: "taskStartedAtCache")
        defaults.removeObject(forKey: "clearedCompletedIds")
        refresh()
        runUsageMaintenanceSoon()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if let updateItem = updateMenuItem() {
            menu.addItem(updateItem)
            menu.addItem(.separator())
        }

        let open = NSMenuItem(title: "Open Codex", action: #selector(openCodex), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let settings = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Codex Status", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func updateMenuItem() -> NSMenuItem? {
        switch updateState {
        case .idle:
            return nil
        case .checking:
            let item = NSMenuItem(title: "Checking for updates...", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case .available:
            let item = NSMenuItem(title: "Update available", action: #selector(installAvailableUpdate), keyEquivalent: "")
            item.target = self
            return item
        case .downloading:
            let item = NSMenuItem(title: "Downloading update...", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case .installing:
            let item = NSMenuItem(title: "Installing update...", action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case .error:
            let item = NSMenuItem(title: "Update check failed", action: #selector(openReleasesPage), keyEquivalent: "")
            item.target = self
            return item
        }
    }

    @objc private func installAvailableUpdate() {
#if canImport(Sparkle)
        if let updater = updaterController?.updater, updater.canCheckForUpdates {
            installRequestedFromMenu = true
            updateState = .downloading
            render()
            updater.automaticallyDownloadsUpdates = true
            updater.checkForUpdatesInBackground()
            return
        }
#endif
        openReleasesPage()
    }

    @objc private func openReleasesPage() {
        NSWorkspace.shared.open(repositoryURL.appendingPathComponent("releases"))
    }

    private var isShowingInstalledUpdateNotice: Bool {
        guard let updateInstalledNoticeUntil else { return false }
        return Date() < updateInstalledNoticeUntil
    }

    private func consumeInstalledUpdateMarker() {
        guard let expectedBuild = defaults.string(forKey: "pendingInstalledUpdateBuild"),
              let currentBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              expectedBuild == currentBuild else { return }
        defaults.removeObject(forKey: "pendingInstalledUpdateBuild")
        defaults.synchronize()
        updateInstalledNoticeUntil = Date().addingTimeInterval(3)
    }

    private func configureUpdater() {
#if canImport(Sparkle)
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String != nil else { return }
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
#endif
    }

    private func checkForUpdatesIfNeeded(force: Bool) {
        guard force || Date().timeIntervalSince(lastUpdateCheck) >= 24 * 60 * 60 else { return }
        guard !updateCheckInFlight else { return }
#if canImport(Sparkle)
        guard let updater = updaterController?.updater, updater.canCheckForUpdates else { return }
        updateCheckInFlight = true
        lastUpdateCheck = Date()
        updateState = .checking
        render()
        updater.checkForUpdateInformation()
#endif
    }

    private func scheduleMidnightUpdateCheck() {
        updateTimer?.invalidate()
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(24 * 60 * 60)
        let midnight = calendar.startOfDay(for: tomorrow)
        let timer = Timer(fireAt: midnight, interval: 0, target: self, selector: #selector(runScheduledUpdateCheck), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    @objc private func runScheduledUpdateCheck() {
        checkForUpdatesIfNeeded(force: true)
        scheduleMidnightUpdateCheck()
    }

    @objc private func openCodex() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Codex.app"))
        }
    }

    @objc private func openConversationFromMenu(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ActiveItem else {
            openCodex()
            return
        }
        openItem(item)
    }

    private func showStatusMenu() {
        menuNeedsUpdate(statusMenu)
        statusItem.popUpMenu(statusMenu)
    }

    private func showConversationMenu() {
        conversationMenu.removeAllItems()

        guard !snapshot.activeItems.isEmpty else {
            let item = NSMenuItem(title: "Open Codex", action: #selector(openCodex), keyEquivalent: "")
            item.target = self
            conversationMenu.addItem(item)
            statusItem.popUpMenu(conversationMenu)
            return
        }

        let headerTitle = snapshot.kind == .completed ? "Completed conversations" : "Active conversations"
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        conversationMenu.addItem(header)
        conversationMenu.addItem(.separator())

        for item in snapshot.activeItems {
            let elapsed: String
            if let completedAt = item.completedAt {
                elapsed = " - \(formatDuration(from: item.startedAt, to: completedAt))"
            } else {
                elapsed = " - \(formatElapsed(since: item.startedAt))"
            }

            let entry = NSMenuItem(
                title: "\(truncatedConversationTitle(item.title))\(elapsed)",
                action: #selector(openConversationFromMenu(_:)),
                keyEquivalent: ""
            )
            entry.target = self
            entry.representedObject = item
            conversationMenu.addItem(entry)
        }

        statusItem.popUpMenu(conversationMenu)
    }

    private func openItem(_ item: ActiveItem) {
        openConversation(id: item.id)
        if let end = item.completedAt, let key = item.turnKey { dismissed[key] = end }
        refresh()
    }

    private func openConversation(id: String) {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/\(id)"

        if let url = components.url, NSWorkspace.shared.open(url) {
            return
        }

        openCodex()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func openSettings() {
        if let settingsWindow {
            updateSettingsUsageStats()
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 650),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        window.center()
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)

        let content = NSView(frame: window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 680, height: 650))
        content.autoresizingMask = [.width, .height]
        content.appearance = NSAppearance(named: .darkAqua)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(red: 0.078, green: 0.078, blue: 0.078, alpha: 1).cgColor

        let primaryTextColor = NSColor(calibratedWhite: 0.88, alpha: 1)
        let secondaryTextColor = NSColor(calibratedWhite: 0.62, alpha: 1)

        func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor? = nil) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = NSFont.systemFont(ofSize: size, weight: weight)
            field.textColor = color ?? primaryTextColor
            field.lineBreakMode = .byTruncatingTail
            return field
        }

        func makeGroup(_ frame: NSRect) -> NSView {
            let view = NSView(frame: frame)
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor(red: 0.125, green: 0.125, blue: 0.125, alpha: 1).cgColor
            view.layer?.cornerRadius = 8
            view.layer?.borderWidth = 1
            view.layer?.borderColor = NSColor.white.withAlphaComponent(0.075).cgColor
            return view
        }

        func addSeparator(to group: NSView, y: CGFloat) {
            let separator = NSView(frame: NSRect(x: 0, y: y, width: group.bounds.width, height: 1))
            separator.autoresizingMask = [.width]
            separator.wantsLayer = true
            separator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
            group.addSubview(separator)
        }

        func addRowText(to group: NSView, y: CGFloat, title: String, detail: String) {
            let titleField = label(title, size: 13, weight: .regular)
            titleField.frame = NSRect(x: 24, y: y + 37, width: 340, height: 18)
            group.addSubview(titleField)

            let detailField = label(detail, size: 12, weight: .regular, color: secondaryTextColor)
            detailField.frame = NSRect(x: 24, y: y + 15, width: 400, height: 18)
            group.addSubview(detailField)
        }

        func filterButton(_ title: String, tag: Int, frame: NSRect, action: Selector) -> NSButton {
            let button = NSButton(title: title, target: self, action: action)
            button.frame = frame
            button.tag = tag
            button.isBordered = false
            button.bezelStyle = .regularSquare
            button.alignment = .center
            button.setButtonType(.momentaryChange)
            return button
        }

        let statsSection = label("Activity", size: 14, weight: .semibold)
        statsSection.frame = NSRect(x: 44, y: 604, width: 200, height: 20)
        content.addSubview(statsSection)

        let dateFilters = [
            ("24H", 2204, NSRect(x: 430, y: 480, width: 40, height: 22)),
            ("7D", 2200, NSRect(x: 478, y: 480, width: 28, height: 22)),
            ("30D", 2201, NSRect(x: 514, y: 480, width: 38, height: 22)),
            ("60D", 2202, NSRect(x: 560, y: 480, width: 38, height: 22)),
            ("All", 2203, NSRect(x: 606, y: 480, width: 30, height: 22))
        ]
        dateFilters.forEach { title, tag, frame in
            content.addSubview(filterButton(title, tag: tag, frame: frame, action: #selector(changeUsageWindow(_:))))
        }

        let sourceFilters = [
            ("All work", 2210, NSRect(x: 32, y: 480, width: 92, height: 22)),
            ("Main", 2211, NSRect(x: 122, y: 480, width: 58, height: 22)),
            ("Subagents", 2212, NSRect(x: 178, y: 480, width: 104, height: 22))
        ]
        sourceFilters.forEach { title, tag, frame in
            content.addSubview(filterButton(title, tag: tag, frame: frame, action: #selector(changeUsageSource(_:))))
        }

        let statsGroup = makeGroup(NSRect(x: 44, y: 510, width: 592, height: 72))
        content.addSubview(statsGroup)

        let statTitles = ["Turns completed", "Total active time", "Average duration", "Longest turn"]
        let statWidth: CGFloat = statsGroup.bounds.width / 4
        for index in 0..<4 {
            if index > 0 {
                let divider = NSView(frame: NSRect(x: statWidth * CGFloat(index), y: 15, width: 1, height: 36))
                divider.wantsLayer = true
                divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
                statsGroup.addSubview(divider)
            }

            let value = label("", size: 16, weight: .regular)
            value.alignment = .center
            value.font = NSFont.monospacedDigitSystemFont(ofSize: 16, weight: .regular)
            value.frame = NSRect(x: statWidth * CGFloat(index), y: 35, width: statWidth, height: 22)
            value.tag = 2100 + index
            statsGroup.addSubview(value)

            let title = label(statTitles[index], size: 12, weight: .regular, color: secondaryTextColor)
            title.alignment = .center
            title.frame = NSRect(x: statWidth * CGFloat(index), y: 14, width: statWidth, height: 18)
            statsGroup.addSubview(title)
        }
        let menuSection = label("Menu bar", size: 14, weight: .semibold)
        menuSection.frame = NSRect(x: 44, y: 430, width: 200, height: 20)
        content.addSubview(menuSection)

        let menuGroup = makeGroup(NSRect(x: 44, y: 58, width: 592, height: 350))
        content.addSubview(menuGroup)
        addSeparator(to: menuGroup, y: 280)
        addSeparator(to: menuGroup, y: 210)
        addSeparator(to: menuGroup, y: 140)
        addSeparator(to: menuGroup, y: 70)

        addRowText(to: menuGroup, y: 280, title: "Launch at login", detail: "Open Codex Status automatically when you sign in.")

        let loginSwitch = NSSwitch(frame: NSRect(x: 530, y: 299, width: 34, height: 24))
        loginSwitch.state = launchAtLogin ? .on : .off
        loginSwitch.target = self
        loginSwitch.action = #selector(changeLaunchAtLogin(_:))
        menuGroup.addSubview(loginSwitch)

        addRowText(to: menuGroup, y: 210, title: "Show timer strip", detail: "Show elapsed chat timers next to the Codex icon.")

        let stripSwitch = NSSwitch(frame: NSRect(x: 530, y: 229, width: 34, height: 24))
        stripSwitch.state = showTimerStrip ? .on : .off
        stripSwitch.target = self
        stripSwitch.action = #selector(changeShowTimerStrip(_:))
        menuGroup.addSubview(stripSwitch)

        addRowText(to: menuGroup, y: 140, title: "Max visible timers", detail: "Collapse extra active chats into +N.")

        let maxStepper = NSStepper(frame: NSRect(x: 536, y: 159, width: 28, height: 24))
        maxStepper.minValue = 1
        maxStepper.maxValue = 12
        maxStepper.integerValue = maxMenuBarChats
        menuGroup.addSubview(maxStepper)

        let maxValue = NSTextField(labelWithString: "\(maxMenuBarChats)")
        maxValue.alignment = .right
        maxValue.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        maxValue.frame = NSRect(x: 488, y: 161, width: 38, height: 20)
        menuGroup.addSubview(maxValue)

        maxStepper.target = self
        maxStepper.action = #selector(changeMaxMenuBarChats(_:))
        maxStepper.tag = 1001
        maxValue.tag = 1002

        addRowText(to: menuGroup, y: 70, title: "Icon style", detail: "Choose the status icon shown next to the timers.")

        let styleControl = NSSegmentedControl(labels: ["Outline", "Solid", "Codex"], trackingMode: .selectOne, target: self, action: #selector(changeIconStyle(_:)))
        styleControl.frame = NSRect(x: 382, y: 86, width: 182, height: 28)
        styleControl.segmentStyle = .rounded
        switch iconStyle {
        case .outline:
            styleControl.selectedSegment = 0
        case .solid:
            styleControl.selectedSegment = 1
        case .codex:
            styleControl.selectedSegment = 2
        }
        menuGroup.addSubview(styleControl)

        addRowText(to: menuGroup, y: 0, title: "Shimmer cadence", detail: "Set how often the active icon sweep repeats.")

        let shimmerControl = NSSegmentedControl(labels: ["Often", "Normal", "Calm"], trackingMode: .selectOne, target: self, action: #selector(changeShimmerCadence(_:)))
        shimmerControl.frame = NSRect(x: 382, y: 16, width: 182, height: 28)
        shimmerControl.segmentStyle = .rounded
        let cadence = shimmerCycleSeconds
        shimmerControl.selectedSegment = cadence <= 2.5 ? 0 : cadence <= 4.0 ? 1 : 2
        menuGroup.addSubview(shimmerControl)

        window.contentView = content
        settingsWindow = window
        updateSettingsUsageStats()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func changeMaxMenuBarChats(_ sender: NSStepper) {
        maxMenuBarChats = sender.integerValue
        if let label = settingsWindow?.contentView?.viewWithTag(1002) as? NSTextField {
            label.stringValue = "\(maxMenuBarChats)"
        }
    }

    @objc private func changeIconStyle(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 1:
            iconStyle = .solid
        case 2:
            iconStyle = .codex
        default:
            iconStyle = .outline
        }
    }

    @objc private func changeShowTimerStrip(_ sender: NSSwitch) {
        showTimerStrip = sender.state == .on
    }

    @objc private func changeUsageWindow(_ sender: NSButton) {
        switch sender.tag {
        case 2204:
            usageWindow = .twentyFourHours
        case 2200:
            usageWindow = .sevenDays
        case 2202:
            usageWindow = .sixtyDays
        case 2203:
            usageWindow = .all
        default:
            usageWindow = .thirtyDays
        }
        updateSettingsUsageStats()
    }

    @objc private func changeUsageSource(_ sender: NSButton) {
        switch sender.tag {
        case 2211:
            usageSourceFilter = .main
        case 2212:
            usageSourceFilter = .subagent
        default:
            usageSourceFilter = .all
        }
        updateSettingsUsageStats()
    }

    private func updateSettingsUsageStats(passive: Bool = false) {
        guard let settingsWindow, let content = settingsWindow.contentView,
              !passive || settingsWindow.isVisible else { return }
        if !passive { updateSettingsFilterStyles(in: content) }
        guard let stats = usageSnapshot?.stats(window: usageWindow, source: usageSourceFilter) else {
            for index in 0..<4 {
                (content.viewWithTag(2100 + index) as? NSTextField)?.stringValue = "-"
            }
            return
        }
        guard stats != lastStats else { return }
        lastStats = stats
        let values = [
            "\(stats.turnsCompleted)",
            formatDuration(seconds: stats.totalDurationSeconds),
            stats.turnsCompleted > 0 ? formatDuration(seconds: stats.averageDurationSeconds) : "0s",
            stats.turnsCompleted > 0 ? formatDuration(seconds: stats.longestDurationSeconds) : "0s"
        ]
        for index in 0..<values.count {
            if let field = content.viewWithTag(2100 + index) as? NSTextField {
                field.stringValue = values[index]
            }
        }
    }

    private func updateSettingsFilterStyles(in content: NSView) {
        let selectedWindowTag: Int
        switch usageWindow {
        case .twentyFourHours:
            selectedWindowTag = 2204
        case .sevenDays:
            selectedWindowTag = 2200
        case .thirtyDays:
            selectedWindowTag = 2201
        case .sixtyDays:
            selectedWindowTag = 2202
        case .all:
            selectedWindowTag = 2203
        }

        let selectedSourceTag: Int
        switch usageSourceFilter {
        case .all:
            selectedSourceTag = 2210
        case .main:
            selectedSourceTag = 2211
        case .subagent:
            selectedSourceTag = 2212
        }

        for tag in [2204, 2200, 2201, 2202, 2203, 2210, 2211, 2212] {
            guard let button = content.viewWithTag(tag) as? NSButton else { continue }
            let selected = tag == selectedWindowTag || tag == selectedSourceTag
            let color = NSColor(calibratedWhite: selected ? 0.88 : 0.62, alpha: 1)
            let weight: NSFont.Weight = selected ? .semibold : .regular
            button.attributedTitle = NSAttributedString(
                string: button.title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: weight),
                    .foregroundColor: color
                ]
            )
        }
    }

    @objc private func changeLaunchAtLogin(_ sender: NSSwitch) {
        launchAtLogin = sender.state == .on
        sender.state = launchAtLogin ? .on : .off
    }

    @objc private func changeShimmerCadence(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0:
            shimmerCycleSeconds = 2.5
        case 2:
            shimmerCycleSeconds = 6.0
        default:
            shimmerCycleSeconds = 4.0
        }
    }

    // Coalesce bursts without pushing the deadline back on every write.
    private func refreshSoon() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.refreshScheduled else { return }
            self.refreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.refreshScheduled = false
                self?.refresh()
            }
        }
    }

    private func runUsageMaintenanceSoon() {
        stateQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let store = self.ledger.store else { return }
            let work = self.source.maintenance(store: store, now: Date())
            DispatchQueue.global(qos: .background).async {
                let rows = work.run()
                self.stateQueue.async {
                    self.record(rows, now: Date(), recovering: store)
                }
            }
        }
    }

    private func record(_ rows: [UsageSession], now: Date, recovering baseline: UsageStore? = nil) {
        let revision = ledger.revision
        do {
            try ledger.record(rows, now: now, recovering: baseline)
            lastUsageError = nil
            guard revision != ledger.revision else { return }
            let store = ledger.store
            DispatchQueue.main.async { [weak self] in
                self?.usageSnapshot = store
                self?.updateSettingsUsageStats(passive: true)
            }
        } catch {
            let message = error.localizedDescription
            if lastUsageError != message {
                lastUsageError = message
                NSLog("Codex Status could not update activity: %@", message)
            }
        }
    }

    private func refresh() {
        guard !refreshInFlight else {
            pendingRefresh = true
            return
        }
        pendingRefresh = false
        refreshInFlight = true
        let now = Date()
        dismissed = dismissed.filter { now.timeIntervalSince($0.value) < 10 }
        let cleared = dismissed
        stateQueue.async { [weak self] in
            guard let self else { return }
            let running = self.cachedIsCodexRunning(now: now)
            let (next, rows) = self.source.snapshot(now: now, codexRunning: running, dismissed: cleared,
                                                    isAlive: self.isProcessAlive)
            if self.debugLoggingEnabled {
                self.writeDebug(codexRunning: running, selected: next.debugSummary)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshInFlight = false
                if self.snapshot.kind != next.kind || self.snapshot.activeItems != next.activeItems {
                    self.snapshot = next
                    self.render()
                }
                self.updateSettingsUsageStats(passive: true)
                if self.pendingRefresh { self.refreshSoon() }
            }
            self.record(rows, now: now)
        }
    }

    private func updateRenderTimers() {
        let animate = snapshot.kind == .command
        if animate && animationTimer == nil {
            let timer = Timer(timeInterval: animationInterval, repeats: true) { [weak self] _ in
                guard let self, self.shouldAnimateIcon() else { return }
                self.renderLogo()
            }
            RunLoop.main.add(timer, forMode: .common)
            animationTimer = timer
        } else if !animate {
            animationTimer?.invalidate()
            animationTimer = nil
        }

        let ticking = (animate && showTimerStrip) || isShowingInstalledUpdateNotice || showsUpdateBadge()
        if ticking && displayTimer == nil {
            let timer = Timer(timeInterval: displayInterval, repeats: true) { [weak self] _ in self?.render() }
            RunLoop.main.add(timer, forMode: .common)
            displayTimer = timer
        } else if !ticking {
            displayTimer?.invalidate()
            displayTimer = nil
        }
    }

    private func render() {
        updateRenderTimers()
        let icon = currentStatusIcon()
        let segments = (showTimerStrip || isShowingInstalledUpdateNotice) ? statusBarSegments() : []
        statusBarView.configure(icon: icon, segments: segments, font: textFont, showsUpdateBadge: showsUpdateBadge())
        let width = max(26, ceil(statusBarView.intrinsicContentSize.width))
        if statusItem.length != width { statusItem.length = width }
        let size = NSSize(width: width, height: 22)
        if statusBarView.frame.size != size { statusBarView.setFrameSize(size) }
    }

    private func showsUpdateBadge() -> Bool {
        if case .available = updateState {
            return true
        }
        return false
    }

    private func shouldAnimateIcon() -> Bool {
        snapshot.kind == .command && !isShowingInstalledUpdateNotice
    }

    private func renderLogo() {
        statusBarView.updateIcon(currentStatusIcon(), showsUpdateBadge: showsUpdateBadge())
    }

    private func currentStatusIcon() -> NSImage? {
        let (color, colorKey) = statusIconColor()
        let phase = currentShimmerPhase()
        // The sweep has moved entirely beyond the icon by phase 0.50.
        // Reuse the still image so AppKit needn't replicate identical frames.
        let phaseBucket = (0.08..<0.50).contains(phase) ? Int((phase * 120).rounded(.down)) : 0
        let iconKey = "\(iconStyle.rawValue)|\(colorKey)|\(phaseBucket)"
        if iconKey == lastRenderedIconKey, let cachedStatusIcon {
            return cachedStatusIcon
        }
        if let icon = cachedStatusIcons[iconKey] {
            cachedStatusIcon = icon
            lastRenderedIconKey = iconKey
            return icon
        }

        let icon = codexIcon(color: color, active: shouldAnimateIcon(), phase: phase)
        if cachedStatusIcons.count > 192 {
            cachedStatusIcons.removeAll(keepingCapacity: true)
        }
        cachedStatusIcons[iconKey] = icon
        cachedStatusIcon = icon
        lastRenderedIconKey = iconKey
        return icon
    }

    private func currentShimmerPhase() -> CGFloat {
        guard shouldAnimateIcon() else { return 0 }
        let cadence = max(0.1, shimmerCycleSeconds)
        let elapsed = Date().timeIntervalSince(animationStartedAt)
        let progress = elapsed.truncatingRemainder(dividingBy: cadence) / cadence
        return CGFloat(progress)
    }

    private func statusIconColor() -> (NSColor, String) {
        if isShowingInstalledUpdateNotice {
            return (recentColor, "updated")
        }
        let color: NSColor
        let key: String
        switch snapshot.kind {
        case .command:
            color = activeColor
            key = "active"
        case .completed:
            color = NSColor.systemTeal
            key = "completed"
        case .running:
            color = NSColor.systemTeal
            key = "running"
        case .idle:
            color = NSColor.systemRed
            key = "idle"
        }
        return (color, key)
    }

    private func statusBarSegments() -> [StatusBarContentView.Segment] {
        if isShowingInstalledUpdateNotice {
            return [StatusBarContentView.Segment(
                title: "Updated",
                item: nil,
                completed: false,
                updated: true,
                opensCodex: false,
                opensMenu: false
            )]
        }
        let entries = menuBarTimerEntries()
        let overflow = max(0, snapshot.activeItems.count - max(1, maxMenuBarChats))
        let opensDirectly = snapshot.activeItems.count == 1
        var segments = entries.map { entry in
            StatusBarContentView.Segment(
                title: entry.title,
                item: opensDirectly ? entry.item : nil,
                completed: entry.completed,
                updated: false,
                opensCodex: entry.opensCodex,
                opensMenu: entry.opensMenu || (!opensDirectly && entry.item != nil)
            )
        }

        if overflow > 0 {
            segments.append(StatusBarContentView.Segment(
                title: "+\(overflow)",
                item: nil,
                completed: false,
                updated: false,
                opensCodex: false,
                opensMenu: true
            ))
        }

        return segments
    }

    private func menuBarTimerEntries() -> [(title: String, item: ActiveItem?, completed: Bool, opensCodex: Bool, opensMenu: Bool)] {
        switch snapshot.kind {
        case .command:
            return timerEntries(for: snapshot.activeItems, completed: false)
        case .completed:
            return timerEntries(for: snapshot.activeItems, completed: true)
        case .running, .idle:
            return [("No active chats", nil, false, true, false)]
        }
    }

    private func timerEntries(for items: [ActiveItem], completed: Bool) -> [(title: String, item: ActiveItem?, completed: Bool, opensCodex: Bool, opensMenu: Bool)] {
        let visibleLimit = max(1, maxMenuBarChats)
        return items.prefix(visibleLimit).map { item -> (title: String, item: ActiveItem?, completed: Bool, opensCodex: Bool, opensMenu: Bool) in
            if completed, let completedAt = item.completedAt {
                return (formatDuration(from: item.startedAt, to: completedAt), item, true, false, false)
            }

            return (formatElapsed(since: item.startedAt), item, false, false, false)
        }
    }

    private func codexIcon(color: NSColor, active: Bool, phase: CGFloat) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        let shimmerStart: CGFloat = 0.08
        let shimmerDuration: CGFloat = 0.60
        let shimmerActive = active && phase >= shimmerStart && phase <= shimmerStart + shimmerDuration
        let sweepProgress = max(0, min(1, (phase - shimmerStart) / shimmerDuration))

        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        NSGraphicsContext.current?.shouldAntialias = true

        let selectedLogo: NSImage?
        switch iconStyle {
        case .outline:
            selectedLogo = outlineLogo ?? templateLogo
        case .solid:
            selectedLogo = templateLogo
        case .codex:
            selectedLogo = startupLogo ?? outlineLogo ?? templateLogo
        }

        if let logo = selectedLogo {
            let rect = NSRect(origin: .zero, size: size)
            if iconStyle == .codex {
                logo.draw(in: rect, from: .zero, operation: .sourceOver, fraction: active ? 1 : 0.72)
            } else {
                color.set()
                logo.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                rect.fill(using: .sourceAtop)
            }

            if shimmerActive, let cgImage = logo.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let context = NSGraphicsContext.current?.cgContext
                context?.saveGState()
                context?.clip(to: rect, mask: cgImage)

                let sweepWidth = size.width * 0.58
                let x = -sweepWidth + (size.width + sweepWidth * 2.2) * sweepProgress
                let sweepRect = NSRect(x: x, y: 0, width: sweepWidth, height: size.height)
                let gradient = NSGradient(colors: [
                    NSColor.white.withAlphaComponent(0.0),
                    NSColor.white.withAlphaComponent(0.30),
                    NSColor.white.withAlphaComponent(0.75),
                    NSColor.white.withAlphaComponent(0.30),
                    NSColor.white.withAlphaComponent(0.0)
                ])
                gradient?.draw(in: sweepRect, angle: 0)
                context?.restoreGState()
            }
        } else {
            color.setStroke()
            let path = NSBezierPath(roundedRect: NSRect(x: 3, y: 3, width: 12, height: 12), xRadius: 4, yRadius: 4)
            path.lineWidth = 2
            path.stroke()
        }

        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    private func isCodexRunning() -> Bool {
        if NSWorkspace.shared.runningApplications.contains(where: { app in
            app.bundleIdentifier == "com.openai.codex" || app.localizedName == "Codex"
        }) {
            return true
        }

        return pgrepMatches(pattern: "/Applications/Codex[.]app|Codex[.]app/Contents/MacOS/Codex|codex app-server|cua_node/bin/node")
    }

    private func pgrepMatches(pattern: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-a", "-f", pattern]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
        } catch {
            return false
        }

        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    private func cachedIsCodexRunning(now: Date) -> Bool {
        guard now.timeIntervalSince(lastCodexProcessCheck) >= 5 else {
            return cachedCodexRunning
        }
        lastCodexProcessCheck = now
        cachedCodexRunning = isCodexRunning()
        return cachedCodexRunning
    }

    private func isProcessAlive(pid: Int) -> Bool {
        guard pid > 0, pid <= Int(Int32.max) else { return false }
        return kill(pid_t(pid), 0) == 0
    }

    private func writeDebug(codexRunning: Bool, selected: String) {
        let payload: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "selected": selected,
            "codexRunning": codexRunning
        ]

        do {
            let dir = URL(fileURLWithPath: debugPath).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: debugPath), options: [.atomic])
            try data.write(to: URL(fileURLWithPath: "/tmp/codex-status-debug.json"), options: [.atomic])
        } catch {
            let fallback = "{\"selected\":\"\(selected)\",\"debugError\":\"\(error.localizedDescription)\"}\n"
            try? fallback.write(toFile: "/tmp/codex-status-debug-error.json", atomically: true, encoding: .utf8)
        }
    }

    private func truncatedConversationTitle(_ title: String, limit: Int = 50) -> String {
        let normalized = title
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.count > limit else { return normalized }
        let end = normalized.index(normalized.startIndex, offsetBy: max(0, limit - 3))
        return "\(normalized[..<end])..."
    }

    private func formatElapsed(since date: Date) -> String {
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        return formatDuration(seconds: seconds)
    }

    private func formatDuration(from start: Date, to end: Date) -> String {
        formatDuration(seconds: max(0, Int(end.timeIntervalSince(start))))
    }

    private func formatDuration(seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }

}

#if canImport(Sparkle)
extension CodexStatusController: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if installRequestedFromMenu {
            updateState = .downloading
        } else {
            updateState = .available(version: item.displayVersionString, url: item.infoURL ?? item.fileURL)
        }
        render()
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        if installRequestedFromMenu {
            installRequestedFromMenu = false
            updateState = .error("The update is no longer available. Please try again later.")
        } else {
            updateState = .idle
        }
        render()
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        guard installRequestedFromMenu else { return false }
        defaults.set(item.versionString, forKey: "pendingInstalledUpdateBuild")
        defaults.synchronize()
        updateState = .installing
        render()
        immediateInstallHandler()
        return true
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        updateCheckInFlight = false
        if autoUpdateTestPending, error == nil {
            autoUpdateTestPending = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.installAvailableUpdate()
            }
            return
        }
        if installRequestedFromMenu, let error {
            installRequestedFromMenu = false
            updateState = .error(error.localizedDescription)
            render()
        } else if error != nil {
            updateState = .idle
            render()
        }
    }
}
#endif

let app = NSApplication.shared
let controller = CodexStatusController()
withExtendedLifetime(controller) {
    app.run()
}
