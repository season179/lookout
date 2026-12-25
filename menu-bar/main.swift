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

@MainActor
final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let headline = NSMenuItem()
    private var details: [NSMenuItem] = []
    private var shown: Health?
    private var lastDrex: Date?
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        headline.isEnabled = false
        menu.addItem(headline)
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

    /// Full-strength text. The menu dims plain titles of items that do nothing.
    private func legible(_ text: String, _ font: NSFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
    }

    private func show(_ status: Status, now: Date) {
        lastDrex = status.lastDrex
        let lines = status.details(now: now)
        headline.attributedTitle = legible(status.headline, .boldSystemFont(ofSize: NSFont.systemFontSize))
        while details.count < lines.count {
            let line = NSMenuItem()
            line.isEnabled = false
            details.append(line)
            menu.insertItem(line, at: details.count)
        }
        for (index, line) in details.enumerated() {
            line.isHidden = index >= lines.count
            if index < lines.count { line.attributedTitle = legible(lines[index], .menuFont(ofSize: 0)) }
        }

        guard let button = item.button else { return }
        if shown != status.health {
            button.image = status.health.icon
            shown = status.health
        }
        button.toolTip = (["Lookout: " + status.headline] + lines).joined(separator: "\n")
        button.setAccessibilityLabel("Lookout: " + status.headline)
        button.setAccessibilityHelp(lines.joined(separator: ". "))
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let menuBar = MenuBar()
    app.setActivationPolicy(.accessory)
    app.delegate = menuBar
    // The application keeps only a weak reference to its delegate.
    withExtendedLifetime(menuBar) { app.run() }
}
