import AppKit

/// Reads the report and its date from one open file, so that the two always match.
func readReport() -> (data: Data, modified: Date)? {
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    let file = open(home + "/.local/state/t3-worker-monitor/latest.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 16_000_000,
          let data = try? handle.readToEnd() ?? Data()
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
final class RowView: NSView {
    enum Style { case title, plain, header, line }
    private let label = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")

    init(_ style: Style) {
        let height: CGFloat = style == .title ? 26 : 21
        super.init(frame: NSRect(x: 0, y: 0, width: 410, height: height))
        let size = NSFont.menuFont(ofSize: 0).pointSize
        let left: CGFloat = 16, column: CGFloat = style == .line ? 148 : left
        // Equal digit widths keep the text still while the times count.
        value.font = switch style {
        case .title: .systemFont(ofSize: size + 1, weight: .bold)
        case .header: .systemFont(ofSize: size - 1, weight: .semibold)
        case .plain, .line: .monospacedDigitSystemFont(ofSize: size, weight: .regular)
        }
        label.font = .systemFont(ofSize: size)
        label.textColor = .secondaryLabelColor
        value.textColor = .labelColor
        for (field, x, end) in [(label, left, column), (value, column, frame.width - left)] {
            field.lineBreakMode = .byTruncatingTail
            let line = ceil(field.intrinsicContentSize.height)
            field.frame = NSRect(x: x, y: ((height - line) / 2).rounded(), width: end - x, height: line)
            field.setAccessibilityElement(false)
            addSubview(field)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ text: String, label name: String = "") {
        label.stringValue = name
        value.stringValue = text
        setAccessibilityLabel(name.isEmpty ? text : name + ": " + text)
    }
}

@MainActor
final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let headline = RowView(.title)
    private let summary = RowView(.plain)
    /// The items between the summary and Quit, and the sections that they were made for.
    private var body: [NSMenuItem] = []
    private var lines: [RowView] = []
    private var layout: [String] = []
    private var shown: Health?
    private var lastDrex: Date?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.autosaveName = "Lookout"
        menu.autoenablesItems = false
        menu.delegate = self
        for row in [headline, summary] { menu.addItem(menuItem(row)) }
        menu.addItem(.separator())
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

    @objc private func refresh() {
        let status = check()
        if status.health == .unavailable, shown != nil, shown != .unavailable {
            // Allow a write in progress to finish without blocking menu input.
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(retryRead), object: nil)
            perform(#selector(retryRead), with: nil, afterDelay: 0.1, inModes: [.common])
            return
        }
        show(status, now: Date())
    }

    @objc private func retryRead() { show(check(), now: Date()) }

    private func check() -> Status {
        let report = readReport()
        return assess(data: report?.data, modified: report?.modified, now: Date(), lastDrex: lastDrex)
    }

    /// Replaces the section rows, but only when the number of lines changes.
    private func lay(_ sections: [Section]) {
        let wanted = sections.map { "\($0.title) \($0.lines.count)" }
        guard wanted != layout else { return }
        body.forEach(menu.removeItem)
        body = []
        lines = []
        for section in sections {
            let header = RowView(.header)
            header.show(section.title)
            let added = section.lines.map { _ in RowView(.line) }
            lines += added
            body += [.separator()] + ([header] + added).map(menuItem)
        }
        for (index, item) in body.enumerated() { menu.insertItem(item, at: index + 2) }
        layout = wanted
    }

    private func menuItem(_ row: RowView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = row
        return item
    }

    private func show(_ status: Status, now: Date) {
        lastDrex = status.lastDrex
        let sections = status.sections(now: now)
        let overview = status.summary(now: now)
        headline.show(status.headline)
        summary.show(overview)
        lay(sections)
        for (row, line) in zip(lines, sections.flatMap(\.lines)) { row.show(line.value, label: line.label) }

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
