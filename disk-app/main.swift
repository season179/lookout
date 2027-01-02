// Lookout.app: shows saved disk alerts and waiting worktree cleanups, and posts their notifications. It also posts those of
// the worker monitor.
import AppKit
import UserNotifications

/// One category gives every notification a View Report button. A click on the notification itself does the same.
private let category = "disk-report", viewReport = "view-report"

func registerCategory() {
    let view = UNNotificationAction(identifier: viewReport, title: "View Report", options: [.foreground])
    UNUserNotificationCenter.current().setNotificationCategories(
        [UNNotificationCategory(identifier: category, actions: [view], intentIdentifiers: [])])
}

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

/// Posts one saved alert. It never asks for permission, because it runs without a window.
private func notify(_ id: String) async -> Never {
    guard let event = History.load().event(id: id), let id = event.id else { fail("No saved disk alert has this ID.") }
    let center = UNUserNotificationCenter.current()
    let status = await center.notificationSettings().authorizationStatus
    guard status == .authorized || status == .provisional else { fail("Notifications are off for Lookout. Open Lookout to allow them.") }
    registerCategory()
    let content = UNMutableNotificationContent()
    content.title = "Lookout · Disk"
    content.body = event.notificationBody
    content.categoryIdentifier = category
    do {
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    } catch { fail("macOS refused the notification: \(error.localizedDescription)") }
    exit(0)
}

/// Shows and withdraws notifications about worker approvals. Like the one above, it never asks for permission.
private func showWorkerNotices() async -> Never {
    guard let data = try? FileHandle.standardInput.read(upToCount: WorkerNotices.limit + 1), let wanted = WorkerNotices.parse(data) else {
        fail("The list of notifications is not valid.")
    }
    let center = UNUserNotificationCenter.current()
    do {
        try await wanted.apply(present: await center.deliveredNotifications().map(\.request.identifier), withdraw: { old in
            center.removeDeliveredNotifications(withIdentifiers: old)
            // Removal is asynchronous. Wait for a reply before this short-lived program ends.
            _ = await center.deliveredNotifications()
        }, post: { notice in
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { fail("Notifications are off for Lookout. Open Lookout to allow them.") }
            let content = UNMutableNotificationContent()
            content.title = "Lookout · Worker waiting"
            content.subtitle = notice.thread
            content.body = notice.text
            try await center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
        })
    } catch { fail("macOS refused the notification: \(error.localizedDescription)") }
    exit(0)
}

@MainActor
final class Lookout: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let setup: Bool
    private let reports = Reports()
    private let cleanup = Cleanup(load: { CleanupStore.load() }, save: { try CleanupStore.snooze($0, until: $1) })
    private lazy var window = makeReportWindow(reports)
    private lazy var cleanupWindow: NSWindow = {
        let window = makeCleanupWindow(cleanup)
        window.delegate = self
        return window
    }()
    private var opened = false
    /// A click led to T3 Code, so this app has nothing to show.
    private var passedOn = false

    init(setup: Bool) { self.setup = setup }

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerCategory()
        reports.fixPermission = { [weak self] in self?.fixPermission() }
        cleanup.fixPermission = { [weak self] in self?.fixPermission() }
        let launch = notification.userInfo ?? [:]
        if let response = launch[NSApplication.launchUserNotificationUserInfoKey] as? UNNotificationResponse {
            open(response.notification.request.identifier, response.actionIdentifier)
        } else if opened {
            // A link from the menu arrives before launch ends.
        } else if setup {
            askPermission { [weak self] in self?.quitUnopened() }
            // Without an answer, the window can still ask later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.quitUnopened() }
        } else if launch[NSApplication.launchIsDefaultUserInfoKey] as? Bool == false {
            // Something else started the app, perhaps a click that has not arrived. Do not flash the wrong alert.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                if let self, !self.opened, !self.passedOn { self.openLatest() }
            }
        } else {
            openLatest()
        }
    }

    private func quitUnopened() { if !opened { NSApp.terminate(nil) } }

    // MARK: Opening reports

    /// A click can arrive before or after launch ends. It always wins over the newest alert.
    private func open(_ id: String, _ action: String) {
        guard [UNNotificationDefaultActionIdentifier, viewReport].contains(action) else { return }
        // Disk alerts use a plain UUID, so the prefix cannot match one.
        guard !id.hasPrefix("cleanup-") else { return openCleanup(notice: id) }
        guard !id.hasPrefix(WorkerNotices.prefix) else { return openT3() }
        reports.show(id: id)
        present(window)
    }

    /// The lead's thread is in T3 Code. T3 has no link to one thread, so this only brings the app forward.
    private func openT3() {
        passedOn = true
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.t3tools.t3code") else { return quitUnopened() }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self.quitUnopened() } }
        }
    }

    private func openCleanup(notice: String?) {
        cleanup.show(notice: notice)
        cleanup.watch(true)
        present(cleanupWindow)
    }

    /// The menu opens this link in this app, also when the app is already open.
    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "local-lookout" && $0.host() == "cleanup" }) { openCleanup(notice: nil) }
    }

    func windowWillClose(_ notification: Notification) { cleanup.watch(false) }

    private func openLatest() {
        reports.showLatest()
        present(window)
    }

    private func present(_ window: NSWindow) {
        opened = true
        NSApp.setActivationPolicy(.regular)
        checkPermission()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openLatest()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard opened else { return }
        reports.reload()
        cleanup.reload()
        checkPermission()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: Notifications

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let id = response.notification.request.identifier, action = response.actionIdentifier
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.open(id, action) }
            done()
        }
    }

    private func checkPermission() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let permission: Permission = switch settings.authorizationStatus {
            case .authorized, .provisional: .allowed
            case .notDetermined: .undecided
            case .denied: .denied
            default: .unknown
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.reports.permission = permission
                    self.cleanup.permission = permission
                }
            }
        }
    }

    private func askPermission(then done: @escaping @MainActor () -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated(done) }
        }
    }

    /// macOS asks only once. After a refusal, only System Settings can allow notifications.
    private func fixPermission() {
        guard reports.permission == .denied else { return askPermission { [weak self] in self?.checkPermission() } }
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id="
        if let url = URL(string: pane + (Bundle.main.bundleIdentifier ?? "")) { NSWorkspace.shared.open(url) }
    }
}

@MainActor
private func makeMenu() -> NSMenu {
    let bar = NSMenu()
    func add(_ title: String, _ items: [(String, Selector, String)]) {
        let menu = NSMenu(title: title)
        for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
        bar.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
    }
    add("Lookout", [("Hide Lookout", #selector(NSApplication.hide(_:)), "h"),
                    ("Quit Lookout", #selector(NSApplication.terminate(_:)), "q")])
    add("Edit", [("Copy", #selector(NSText.copy(_:)), "c"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
    add("Window", [("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
                   ("Close", #selector(NSWindow.performClose(_:)), "w")])
    return bar
}

@MainActor
private func runApp(setup: Bool) {
    let app = NSApplication.shared
    let lookout = Lookout(setup: setup)
    app.setActivationPolicy(setup ? .accessory : .regular)
    app.mainMenu = makeMenu()
    app.delegate = lookout
    // Set before launch ends, or macOS drops the click that started the app.
    UNUserNotificationCenter.current().delegate = lookout
    // Both keep only weak references to their delegate.
    withExtendedLifetime(lookout) { app.run() }
}

private let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "--recent":
    guard arguments.count == 3, let start = Int64(arguments[1]), let end = Int64(arguments[2]) else { fail("Usage: --recent START END", 64) }
    guard let data = recentFiles(start: start, end: end) else { fail("Cannot list recent files.") }
    do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(1) }
case "--notify":
    guard arguments.count == 2 else { fail("Usage: --notify ID", 64) }
    // Lookout stops this program after 5 seconds. End first, with a reason.
    DispatchQueue.global().asyncAfter(deadline: .now() + 4) { fail("macOS did not answer in time.") }
    Task.detached { await notify(arguments[1]) }
    dispatchMain()
case "--worker-notices":
    guard arguments.count == 1 else { fail("Usage: --worker-notices", 64) }
    // The worker monitor stops this program after 5 seconds. End first.
    DispatchQueue.global().asyncAfter(deadline: .now() + 4) { fail("macOS did not answer in time.") }
    Task.detached { await showWorkerNotices() }
    dispatchMain()
case "--cleanup-scan":
    guard arguments.count == 1 else { fail("Usage: --cleanup-scan", 64) }
    Task.detached {
        do { try await runCleanupScan() } catch { fail("The cleanup check failed: \(error.localizedDescription)") }
        exit(0)
    }
    dispatchMain()
case "--orbstack":
    exit(runOrbstack(Array(arguments.dropFirst())))
case "--orbstack-check":
    guard arguments.count == 1 else { fail("Usage: --orbstack-check", 64) }
    exit(runOrbstackCheck())
case "--setup" where arguments.count == 1:
    MainActor.assumeIsolated { runApp(setup: true) }
case let option? where option.hasPrefix("--"):
    fail("Unknown option \(option)", 64)
default:
    MainActor.assumeIsolated { runApp(setup: false) }
}
