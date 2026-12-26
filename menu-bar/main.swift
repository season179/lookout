import AppKit

/// Reads the report and its date from one open file, so that the two always match.
func readReport(_ path: String) -> (data: Data, modified: Date)? {
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    let file = open(home + "/.local/state/" + path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    // Checked again after the read, because the file can grow.
    let limit = 4_000_000
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
          let data = try? handle.read(upToCount: limit + 1) ?? Data(), data.count <= limit
    else { return nil }
    let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
    return (data, Date(timeIntervalSince1970: modified))
}

extension Health {
    /// Always binoculars. Filled means Drex. A second mark means that something needs attention.
    /// Shape carries the meaning, so the icon works without color in light and dark menu bars.
    var icon: NSImage {
        switch self {
        case .drex: return Self.draw("binoculars.fill")
        case .idle, .waiting, .local: return Self.draw("binoculars")
        case .fallback: return Self.draw("binoculars", mark: "exclamationmark.triangle.fill")
        case .stale: return Self.draw("binoculars", mark: "clock", faded: true)
        case .unavailable: return Self.draw("binoculars", mark: "xmark", faded: true)
        }
    }

    private static func draw(_ name: String, mark: String? = nil, faded: Bool = false) -> NSImage {
        func symbol(_ name: String, _ size: CGFloat) -> NSImage {
            let style = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(style) ?? NSImage()
        }
        let base = symbol(name, 14)
        let badge = mark.map { symbol($0, 11) }
        let gap: CGFloat = 3
        let width = base.size.width + (badge.map { gap + $0.size.width } ?? 0)
        let image = NSImage(size: NSSize(width: ceil(width), height: 18), flipped: false) { area in
            func place(_ part: NSImage, x: CGFloat, alpha: CGFloat) {
                let origin = NSPoint(x: x, y: (area.height - part.size.height) / 2)
                part.draw(in: NSRect(origin: origin, size: part.size), from: .zero, operation: .sourceOver, fraction: alpha)
            }
            place(base, x: 0, alpha: faded ? 0.5 : 1)
            if let badge { place(badge, x: base.size.width + gap, alpha: 1) }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// A read-only menu row. macOS dims the text of plain menu items that do nothing, but not of views.
@MainActor
class RowView: NSView {
    static let inset: CGFloat = 16

    init(height: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: 540, height: height))
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Adds one line of text, centered on `middle`. The row speaks for its fields.
    func field(_ font: NSFont, _ color: NSColor, from x: CGFloat, to end: CGFloat, middle: CGFloat) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = font
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.alignment = .left
        field.baseWritingDirection = .leftToRight
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: x, y: (middle - height / 2).rounded(), width: end - x, height: height)
        field.setAccessibilityElement(false)
        addSubview(field)
        return field
    }
}

/// A line of text, or a label and its value.
final class LineView: RowView {
    enum Style { case title, plain, header, line }
    private var label: NSTextField?
    private var value: NSTextField!

    init(_ style: Style, _ text: String = "") {
        super.init(height: style == .title ? 26 : 21)
        let size = NSFont.menuFont(ofSize: 0).pointSize
        let middle = frame.height / 2, end = frame.width - Self.inset, column: CGFloat = 148
        // Equal digit widths keep the text still while the times count.
        let font: NSFont = switch style {
        case .title: .systemFont(ofSize: size + 1, weight: .bold)
        case .header: .systemFont(ofSize: size - 1, weight: .semibold)
        case .plain, .line: .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        }
        if style == .line {
            label = field(.systemFont(ofSize: size), .secondaryLabelColor, from: Self.inset, to: column, middle: middle)
        }
        value = field(font, .labelColor, from: style == .line ? column : Self.inset, to: end, middle: middle)
        show(text)
    }

    func show(_ text: String, label name: String = "") {
        label?.stringValue = name
        value.stringValue = text
        setAccessibilityLabel(name.isEmpty ? text : name + ": " + text)
    }
}

/// A task: its title, role and Drex timing, with its state below. A bold reason means that it needs attention.
final class TaskView: RowView {
    private var title: NSTextField!
    private var role: NSTextField!
    private var state: NSTextField!
    private let size = NSFont.menuFont(ofSize: 0).pointSize

    init() {
        super.init(height: 42)
        let end = frame.width - Self.inset, column = end - 208
        title = field(.systemFont(ofSize: size), .labelColor, from: Self.inset, to: column - 8, middle: 30)
        // Long titles often differ, or carry their number, at the end.
        title.lineBreakMode = .byTruncatingMiddle
        role = field(.monospacedDigitSystemFont(ofSize: size - 2, weight: .regular), .secondaryLabelColor, from: column, to: end, middle: 30)
        role.alignment = .right
        // Equal digit widths keep the text still while the times count.
        state = field(.monospacedDigitSystemFont(ofSize: size - 1, weight: .regular), .secondaryLabelColor, from: Self.inset, to: end, middle: 12)
    }

    func show(_ task: MonitoredTask, _ times: TimeText) {
        title.stringValue = task.title
        role.stringValue = task.role + " · " + task.checkSummary(now: times.now)
        state.attributedStringValue = styled(task.state(now: times.now), attention: task.needsAttention)
        let full = task.explanation(times)
        if toolTip != full { toolTip = full }
        setAccessibilityLabel(full)
    }

    private func styled(_ text: String, attention: Bool) -> NSAttributedString {
        let cut = NSMutableParagraphStyle()
        cut.lineBreakMode = .byTruncatingTail
        let styled = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size - 1, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: cut,
        ])
        if attention {
            let reason = (text as NSString).range(of: " · ").location
            styled.addAttributes([
                .font: NSFont.monospacedDigitSystemFont(ofSize: size - 1, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ], range: NSRange(location: 0, length: reason == NSNotFound ? styled.length : reason))
        }
        return styled
    }
}

@MainActor
final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let headline = LineView(.title)
    private let summary = LineView(.plain)
    private let cleanup = NSMenuItem(title: "Worktree Cleanup…", action: #selector(openCleanup), keyEquivalent: "")
    /// The items between the summary and the actions.
    private var body: [NSMenuItem] = []
    private var tasks: [TaskView] = []
    private var more: LineView?
    private var decisions: [LineView] = []
    private var shown: Health?
    private var lastDrex: Date?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.autosaveName = "Lookout"
        menu.autoenablesItems = false
        menu.delegate = self
        for row in [headline, summary] { menu.addItem(menuItem(row)) }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Disk Alerts…", action: #selector(openDiskAlerts), keyEquivalent: "").target = self
        cleanup.target = self
        menu.addItem(cleanup)
        menu.addItem(withTitle: "Quit Lookout Menu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        refresh()

        // Common modes keep the times moving while the menu is open.
        let timer = Timer(timeInterval: 5, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refresh), name: NSWorkspace.didWakeNotification, object: nil)
    }

    func menuWillOpen(_ menu: NSMenu) { refresh() }

    @objc private func openDiskAlerts() { openApp("Disk Alerts", link: nil) }

    /// A plain open shows disk alerts. The link shows worktree cleanup, also when the app is already open.
    @objc private func openCleanup() { openApp("Worktree Cleanup", link: URL(string: "local-lookout://cleanup")) }

    private func openApp(_ name: String, link: URL?) {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let app = URL(fileURLWithPath: home + "/Applications/Lookout.app")
        guard Bundle(url: app)?.bundleIdentifier == "local.lookout.diskreport" else {
            return explain(name, "The Lookout app is not installed. Run ./disk-app/install.sh in the Lookout folder.")
        }
        let finish: @Sendable (NSRunningApplication?, Error?) -> Void = { _, error in
            guard let reason = error?.localizedDescription else { return }
            Task { @MainActor in self.explain(name, reason) }
        }
        let options = NSWorkspace.OpenConfiguration()
        if let link {
            NSWorkspace.shared.open([link], withApplicationAt: app, configuration: options, completionHandler: finish)
        } else {
            NSWorkspace.shared.openApplication(at: app, configuration: options, completionHandler: finish)
        }
    }

    private func explain(_ name: String, _ reason: String) {
        let alert = NSAlert()
        alert.messageText = name + " cannot open"
        alert.informativeText = reason
        NSApp.activate()
        alert.runModal()
    }

    @objc private func refresh() {
        showCleanup(now: Date())
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(retryRead), object: nil)
        let status = check()
        if status.health == .unavailable, shown != nil, shown != .unavailable {
            // Allow a write in progress to finish without blocking menu input.
            perform(#selector(retryRead), with: nil, afterDelay: 0.1, inModes: [.common])
            return
        }
        show(status, now: Date())
    }

    private func showCleanup(now: Date) {
        let status = assessCleanup(data: readReport("lookout/cleanup.json")?.data, now: now)
        if cleanup.badge?.stringValue != status.badge { cleanup.badge = status.badge.map { NSMenuItemBadge(string: $0) } }
        if cleanup.toolTip != status.explanation { cleanup.toolTip = status.explanation }
    }

    @objc private func retryRead() { show(check(), now: Date()) }

    private func check() -> Status {
        let report = readReport("t3-worker-monitor/latest.json")
        return assess(data: report?.data, modified: report?.modified, now: Date(), lastDrex: lastDrex)
    }

    /// Replaces the rows below the summary, but only when their number changes.
    private func lay(tasks taskCount: Int, more hasMore: Bool, decisions lineCount: Int) {
        guard (tasks.count, more != nil, decisions.count) != (taskCount, hasMore, lineCount) else { return }
        body.forEach(menu.removeItem)
        tasks = (0..<taskCount).map { _ in TaskView() }
        more = hasMore ? LineView(.plain) : nil
        decisions = (0..<lineCount).map { _ in LineView(.line) }
        body = []
        if taskCount > 0 {
            let rows: [RowView] = [LineView(.header, "Monitored tasks")] + tasks + (more.map { [$0] } ?? [])
            body += [.separator()] + rows.map(menuItem)
        }
        body += [.separator()] + ([LineView(.header, "Decisions")] + decisions).map(menuItem)
        for (index, item) in body.enumerated() { menu.insertItem(item, at: index + 2) }
    }

    private func menuItem(_ row: RowView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = row
        return item
    }

    private func show(_ status: Status, now: Date) {
        lastDrex = status.lastDrex
        let times = TimeText(now: now)
        let visible = status.visibleTasks, hidden = status.hiddenTasks, lines = status.decisions(times)
        let overview = status.summary(times)
        headline.show(status.headline)
        summary.show(overview)
        lay(tasks: visible.count, more: hidden != nil, decisions: lines.count)
        for (row, task) in zip(tasks, visible) { row.show(task, times) }
        more?.show(hidden ?? "")
        for (row, line) in zip(decisions, lines) { row.show(line.value, label: line.label) }

        guard let button = item.button else { return }
        if shown != status.health {
            button.image = status.health.icon
            shown = status.health
        }
        button.toolTip = "Lookout: " + status.headline + "\n" + overview
        button.setAccessibilityLabel("Lookout: " + status.headline)
        button.setAccessibilityHelp(overview)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // Hint at a visible first position on crowded menu bars. A saved user position wins.
    UserDefaults.standard.register(defaults: ["NSStatusItem Preferred Position Lookout": 320.0])
    let menuBar = MenuBar()
    app.setActivationPolicy(.accessory)
    app.delegate = menuBar
    // The application keeps only a weak reference to its delegate.
    withExtendedLifetime(menuBar) { app.run() }
}
