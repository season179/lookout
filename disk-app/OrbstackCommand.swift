// `lookout orbstack`: preview, status and choices as text or JSON, and the daily check that the disk job starts.
import Foundation

private let help = """
    Usage: lookout orbstack COMMAND

      preview [--json]            Show what a check would remove, keep and skip now. Changes nothing.
      status [--json]             Show the setting, your holds and the last checks. Does not contact Docker.
      enable                      Turn on the daily check for this OrbStack engine. It is off by default.
      disable                     Turn it off. When this returns, Lookout sends no more removals.
      keep KIND NAME              Protect a container, volume or run (a run UUID), with the rest of its test run.
      unkeep KIND NAME            End that protection.

    Lookout removes only containers and volumes that you labeled as disposable. The README explains the labels.
    """

/// Exit codes: 0 done, 1 failed, 3 a partial preview, 64 wrong usage, 69 OrbStack is not available.
func runOrbstack(_ arguments: [String]) -> Int32 {
    let command = arguments.first ?? "help"
    let json = ["preview", "status"].contains(command) && arguments.dropFirst() == ["--json"]
    do {
        switch (command, json ? 1 : arguments.count) {
        case ("help", 0...1), ("--help", 1): print(help)
        case ("preview", 1):
            let preview = OrbstackPreview.read()
            print(json ? try encoded(preview) : preview.text)
            return preview.status == .complete ? 0 : preview.status == .partial ? 3 : 69
        case ("status", 1):
            let report = OrbstackReport.read()
            print(json ? try encoded(report) : report.text)
            return report.settings == "damaged" || report.state == "damaged" ? 1 : 0
        case ("enable", 1): try enable()
        case ("disable", 1): try disable()
        case ("keep", 3), ("unkeep", 3):
            guard let kind = OrbstackHold.Kind(rawValue: arguments[1]) else { fallthrough }
            try command == "keep" ? hold(kind, arguments[2]) : release(kind, arguments[2])
        default:
            complain(help)
            return 64
        }
        return 0
    } catch OrbstackProblem.unavailable(let why) {
        complain(why)
        return 69
    } catch {
        complain((error as? OrbstackProblem)?.text ?? error.localizedDescription)
        if case OrbstackStore.Failure.damaged(let name) = error {
            complain("Move \(OrbstackStore.path(name)) to another name, then run lookout orbstack enable. Add your holds again.")
        }
        return 1
    }
}

private func complain(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

private func encoded(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

// MARK: - Choices

private func enable() throws {
    let runner = OrbstackRunner(.live, engine: nil)
    try runner.identify()
    try OrbstackStore.prepare()
    let changed = try OrbstackStore.locked(OrbstackStore.checkLock, wait: 2) {
        try OrbstackStore.locked(OrbstackStore.settingsLock, wait: 25) {
            var settings = try OrbstackStore.settings() ?? OrbstackSettings()
            var old: OrbstackState?
            do { old = try OrbstackStore.state() } catch OrbstackStore.Failure.damaged { try OrbstackStore.setAside(OrbstackStore.stateFile) }
            if settings.enabled, settings.engine == runner.info?.ID, old != nil { return false }
            // What Lookout saw before this moment does not count. The setting comes last, so a failure leaves it off.
            let clock = orbstackClock()
            try OrbstackStore.save(OrbstackState(due: clock.wall, clock: clock, results: old?.results ?? []), OrbstackStore.stateFile)
            (settings.enabled, settings.engine, settings.since) = (true, runner.info?.ID, clock.wall)
            try OrbstackStore.save(settings, OrbstackStore.settingsFile)
            return true
        }
    }
    print(changed ? "Automatic cleanup of labeled OrbStack test resources is on. The first check runs with the next disk scan, within minutes."
        : "Automatic cleanup is already on.")
    print("The disk job checks once a day. A manual lookout scan also runs the check when it is due.")
    if let note = jobNote() { print(note) }
    print("See what it can remove: lookout orbstack preview. Turn it off: lookout orbstack disable.")
}

private func disable() throws {
    guard try OrbstackStore.settings()?.enabled == true else { return print("Automatic cleanup is already off.") }
    try change { $0.enabled = false }
    print("Automatic cleanup is off. Your holds stay.")
}

/// Waits for a removal that is under way, so the change is complete when the command returns.
private func change(_ body: (inout OrbstackSettings) throws -> Void) throws {
    try OrbstackStore.prepare()
    try OrbstackStore.locked(OrbstackStore.settingsLock, wait: 25) {
        var settings = try OrbstackStore.settings() ?? OrbstackSettings()
        try body(&settings)
        try OrbstackStore.save(settings, OrbstackStore.settingsFile)
    }
}

private func hold(_ kind: OrbstackHold.Kind, _ value: String) throws {
    guard orbstackName(value) == value, kind != .run || UUID(uuidString: value) != nil else {
        throw OrbstackProblem.stop("\(kind == .run ? "A run must be a UUID" : "This is not a valid name or ID").")
    }
    var id = value, name = value, run: String?
    if kind != .run {
        let runner = OrbstackRunner(.live, engine: nil)
        do {
            try runner.identify()
            (id, name, run) = try runner.find(kind, value)
        } catch OrbstackProblem.absent {
            throw OrbstackProblem.stop("OrbStack has no \(kind.rawValue) with this name.")
        } catch OrbstackProblem.unavailable(let why) {
            // A full container ID or a volume name is exact without Docker.
            guard kind == .volume || orbstackIsID(value) else { throw OrbstackProblem.unavailable(why + " Use the full container ID to keep it now.") }
            print("OrbStack is not available, so this protects only the \(kind.rawValue) and not the rest of its run.")
        }
    }
    try change { settings in
        settings.keep.removeAll { $0.kind == kind && $0.id == id }
        guard settings.keep.count < 500 else { throw OrbstackProblem.stop("Lookout can keep 500 holds. End one first.") }
        settings.keep.append(OrbstackHold(kind: kind, id: id, name: name, run: run, since: Int(Date().timeIntervalSince1970)))
    }
    print("Kept: \(kind.rawValue) \(name)\(run == nil ? "" : " and the rest of its test run").")
    print("End this protection: lookout orbstack unkeep \(kind.rawValue) \(id)")
}

private func release(_ kind: OrbstackHold.Kind, _ value: String) throws {
    try change { settings in
        let before = settings.keep.count
        settings.keep.removeAll { $0.kind == kind && ($0.id == value || (kind == .run && $0.id.lowercased() == value.lowercased())) }
        if settings.keep.count == before {
            // Two holds can share a name after a container is created again.
            guard settings.keep.filter({ $0.kind == kind && $0.name == value }).count == 1 else {
                throw OrbstackProblem.stop("No single hold matches. See lookout orbstack status for the IDs.")
            }
            settings.keep.removeAll { $0.kind == kind && $0.name == value }
        }
    }
    print("The protection of \(kind.rawValue) \(value) has ended.")
}

private func jobNote() -> String? {
    var info = stat()
    return lstat(CleanupStore.home.path + "/Library/LaunchAgents/local.lookout.disk.plist", &info) == 0 ? nil
        : "The disk job is not installed, so only a manual lookout scan runs the check."
}

// MARK: - Daily check

/// The disk job calls this after each sample. It does nothing unless the user turned it on and a day has passed.
func runOrbstackCheck() -> Int32 {
    do {
        guard try OrbstackStore.settings()?.enabled == true else { return 0 }
        return try OrbstackStore.locked(OrbstackStore.checkLock, wait: 0) {
            guard let settings = try OrbstackStore.settings(), settings.enabled else { return 0 }
            let clock = orbstackClock()
            /// Without a trusted record of the last check, start again and remove nothing for a day.
            func startOver(_ why: String, _ results: [OrbstackResult] = []) throws -> Int32 {
                var state = OrbstackState(attempted: clock.wall, due: clock.wall + OrbstackInventory.day, clock: clock, results: results)
                state.add(OrbstackResult(started: clock.wall, finished: clock.wall, outcome: .skipped, problems: [why]))
                try OrbstackStore.save(state, OrbstackStore.stateFile)
                complain(why)
                return 1
            }
            let saved: OrbstackState?
            do { saved = try OrbstackStore.state() } catch OrbstackStore.Failure.damaged(let name) {
                try OrbstackStore.setAside(name)
                return try startOver("The record of earlier checks was damaged. Lookout kept a copy and waits a day.")
            }
            guard var state = saved else { return try startOver("The record of earlier checks was missing. Lookout waits a day.") }
            guard !state.clockChanged(clock) else {
                return try startOver("The Mac clock changed. Lookout waits a day before it trusts ages again.", state.results)
            }
            guard clock.wall >= state.due else { return 0 }
            state.clock = clock
            try OrbstackRunner(.live, engine: settings.engine).check(&state)
            return state.results.last?.outcome == .complete ? 0 : 1
        }
    } catch OrbstackStore.Failure.busy { return 0 } catch {
        complain((error as? OrbstackProblem)?.text ?? error.localizedDescription)
        return 1
    }
}

extension OrbstackState {
    func clockChanged(_ now: Clock) -> Bool {
        if attempted > now.wall || due > now.wall + OrbstackInventory.day + 300 { return true }
        return !now.boot.isEmpty && clock.boot == now.boot && abs((now.wall - clock.wall) - (now.steady - clock.steady)) > 600
    }
}

// MARK: - Preview

struct OrbstackPreview: Encodable {
    enum Status: String, Encodable { case complete, partial, unavailable }
    struct Item: Encodable {
        let kind: OrbstackHold.Kind, id: String, name: String, run: String?
        let action: OrbstackVerdict.Action, code: String, reason: String
        let bytes: Int?  // Docker's estimate.
    }
    struct Engine: Encodable { let id: String, docker: String }

    var status = Status.complete
    var problems: [String] = []
    var checked = Int(Date().timeIntervalSince1970)
    var enabled = false
    var engine: Engine?
    // Nil means that Docker did not say. An empty list means that there are none.
    var containers: [Item]?, volumes: [Item]?
    var images: [OrbstackRunner.Image]?
    var builder: OrbstackRunner.Builder?

    private enum Key: String, CodingKey { case version, status, problems, checked, enabled, engine, containers, volumes, images, builder }
    func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: Key.self)
        try box.encode(1, forKey: .version)
        try box.encode(status, forKey: .status)
        try box.encode(problems, forKey: .problems)
        try box.encode(checked, forKey: .checked)
        try box.encode(enabled, forKey: .enabled)
        try box.encode(engine, forKey: .engine)
        try box.encode(containers, forKey: .containers)
        try box.encode(volumes, forKey: .volumes)
        try box.encode(images, forKey: .images)
        try box.encode(builder, forKey: .builder)
    }

    static func read(_ host: OrbstackHost = .live) -> Self {
        var preview = Self()
        let runner = OrbstackRunner(host, engine: nil)
        var settings: OrbstackSettings?, trusted = true
        do { settings = try host.settings() } catch {
            trusted = false
            runner.note(error.localizedDescription + " Lookout does not know your holds, so it would remove nothing.")
        }
        preview.enabled = settings?.enabled ?? false
        do {
            var found = try runner.containers()
            if let info = runner.info { preview.engine = Engine(id: info.ID, docker: orbstackName(info.ServerVersion)) }
            if preview.enabled, settings?.engine != runner.info?.ID {
                runner.note("Automatic cleanup is on for a different OrbStack engine. Run lookout orbstack enable again.")
            }
            found.holds = settings?.keep ?? []
            do { found.seen = try OrbstackStore.state()?.volumes ?? [] } catch { runner.note(error.localizedDescription) }
            func item(_ kind: OrbstackHold.Kind, _ id: String, _ name: String, _ run: String?, _ verdict: OrbstackVerdict, _ bytes: () -> Int?) -> Item {
                let verdict = verdict == .remove && !trusted ? .protect("settings", "Lookout cannot read your holds.") : verdict
                return Item(kind: kind, id: id, name: name, run: run.flatMap { UUID(uuidString: $0) == nil ? nil : $0 },
                            action: verdict.action, code: verdict.code, reason: verdict.text, bytes: bytes())
            }
            do {
                found.volumes = try runner.volumes()
                preview.volumes = found.volumes.map { volume in
                    item(.volume, orbstackName(volume.Name), orbstackName(volume.Name), volume.run, found.verdict(volume: volume)) {
                        volume.UsageData.flatMap { $0.Size >= 0 ? $0.Size : nil }
                    }
                }
            } catch let problem as OrbstackProblem { runner.note(problem.text) }
            do { preview.images = try runner.images() } catch let problem as OrbstackProblem { runner.note(problem.text) }
            do { preview.builder = try runner.builder() } catch let problem as OrbstackProblem { runner.note(problem.text) }
            preview.containers = found.rows.map { row in
                let verdict = found.verdict(container: row)
                return item(.container, row.Id, row.name, row.run, verdict) { verdict == .remove ? runner.size(of: row.Id) : nil }
            }
            preview.status = runner.problems.isEmpty ? .complete : .partial
        } catch {
            let problem = error as? OrbstackProblem ?? .stop(error.localizedDescription)
            runner.note(problem.text)
            if case .unavailable = problem { preview.status = .unavailable } else { preview.status = .partial }
        }
        preview.problems = runner.problems
        return preview
    }

    var text: String {
        var lines: [String]
        switch status {
        case .complete: lines = ["OrbStack cleanup preview: complete. Nothing was changed."]
        case .partial: lines = ["OrbStack cleanup preview: PARTIAL. Some answers are missing, so this list is not complete. Nothing was changed."]
        case .unavailable: lines = ["OrbStack cleanup preview: UNAVAILABLE. This does not mean that there is nothing to clean. Nothing was changed."]
        }
        lines += problems.map { "  Problem: " + $0 }
        lines.append("Automatic cleanup is \(enabled ? "on" : "off").")
        for (items, one, many) in [(containers, "container", "containers"), (volumes, "volume", "volumes")] {
            guard let items else {
                lines += ["", "\(many.capitalized): unknown. Docker gave no complete list."]
                continue
            }
            func count(_ n: Int) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }
            func pick(_ action: OrbstackVerdict.Action) -> [Item] { items.filter { $0.action == action } }
            let go = pick(.remove), known = go.compactMap(\.bytes)
            lines += ["", "\(many.capitalized): \(items.count) in total."]
            lines.append("  Ready to remove: \(go.count)." + (known.isEmpty ? "" : " Docker's estimate: \(orbstackSize(known.reduce(0, +)))"
                + (known.count < go.count ? ", without \(go.count - known.count) unknown sizes." : ".")))
            lines += Self.list(go) { "\($0.name) · \($0.id)" }
            let waiting = pick(.wait)
            if !waiting.isEmpty { lines += ["  Waiting: \(waiting.count)."] + Self.list(waiting) { "\($0.name) · \($0.reason)" } }
            let kept = pick(.protect), ordinary: Set = ["active", "reserved", "referenced"]
            lines.append("  Protected: \(kept.count).")
            lines += Self.list(kept.filter { !ordinary.contains($0.code) }) { "\($0.name) · \($0.reason)" }
            let review = pick(.review)
            if !review.isEmpty {
                lines.append("  For you to review once: \(count(review.count)) not in use and without a Lookout label. Lookout never removes these.")
                lines += Self.list(review) { $0.kind == .container ? "\($0.id.prefix(12)) · \($0.name)" : $0.name }
            }
        }
        lines.append("")
        if let images {
            lines.append("Images: \(images.count) marked as disposable, 0 ready to remove." + (images.isEmpty ? "" : " " + images[0].reason))
            lines += Self.list(images) { "\($0.name) · skipped" }
        } else { lines.append("Images: unknown.") }
        if let builder {
            lines.append("Build cache of this engine: \(orbstackSize(builder.unsharedBytes)) unshared, \(orbstackSize(builder.sharedBytes)) shared with images.")
            lines.append("  Advice only: \(orbstackSize(builder.targetBytes)) unshared is a reasonable target. This is \(builder.overTarget ? "above" : "within") it. "
                + "Docker's own cleanup can manage this. Lookout never changes the builder. See the README.")
        } else { lines.append("Build cache: unknown.") }
        if status != .unavailable {
            lines.append("Docker's estimates are not free space on the Mac. OrbStack can return space later, or a different amount.")
        }
        return lines.joined(separator: "\n")
    }

    private static func list<T>(_ items: [T], _ line: (T) -> String) -> [String] {
        items.prefix(10).map { "    " + line($0) } + (items.count > 10 ? ["    and \(items.count - 10) more. Use --json for all."] : [])
    }
}

func orbstackSize(_ bytes: Int) -> String {
    bytes > 0 && bytes < 10_000_000 ? "less than 0.01 GB" : String(format: "%.2f GB", Double(bytes) / 1e9)
}

// MARK: - Status

struct OrbstackReport: Encodable {
    var version = 1
    var enabled = false
    var settings = "none", state = "none"  // none, ok or damaged
    var running = false
    var engine: String?
    var keep: [OrbstackHold] = []
    var due: Int?
    var results: [OrbstackResult] = []  // The newest is last.
    var problems: [String] = []

    static func read() -> Self {
        var report = Self()
        do {
            if let found = try OrbstackStore.settings() {
                (report.enabled, report.engine, report.keep, report.settings) = (found.enabled, found.engine, found.keep, "ok")
            }
        } catch {
            report.settings = "damaged"
            report.problems.append(error.localizedDescription + " Automatic cleanup cannot run.")
        }
        do {
            if let found = try OrbstackStore.state() {
                (report.due, report.results, report.state) = (report.enabled ? found.due : nil, found.results, "ok")
                do { try OrbstackStore.locked(OrbstackStore.checkLock, wait: 0) {} } catch OrbstackStore.Failure.busy { report.running = true }
                for index in report.results.indices where report.results[index].outcome == .running && !(report.running && index == report.results.count - 1) {
                    report.results[index].outcome = .interrupted
                }
            }
        } catch {
            report.state = "damaged"
            report.problems.append(error.localizedDescription)
        }
        if report.enabled, let note = jobNote() { report.problems.append(note) }
        return report
    }

    var text: String {
        var lines = ["Automatic cleanup of labeled OrbStack test resources is \(settings == "damaged" ? "stopped" : enabled ? "on" : "off")."]
        lines += problems.map { "  Problem: " + $0 }
        if let due { lines.append("Next check: \(running ? "running now" : due <= Int(Date().timeIntervalSince1970) ? "with the next disk scan" : "after " + Self.time(due)).") }
        lines.append("Holds: \(keep.count).")
        lines += keep.map { "  \($0.kind.rawValue) · \($0.name) · \($0.id)" }
        guard let last = results.last else { return (lines + ["No check has run yet."]).joined(separator: "\n") }
        let outcome = switch last.outcome {
        case .running: "running"
        case .complete: "complete"
        case .partial: "PARTIAL"
        case .unavailable: "OrbStack was UNAVAILABLE. Nothing is known"
        case .skipped: "skipped"
        case .interrupted: "INTERRUPTED. Its last request can have an unknown result"
        }
        lines.append("Last check: \(Self.time(last.started)) · \(outcome).")
        lines += last.problems.map { "  Problem: " + $0 }
        let removed = last.actions.filter { $0.status == .removed }
        lines.append("  Removed: \(removed.count). Docker's estimate before removal: \(orbstackSize(removed.compactMap(\.bytes).reduce(0, +))).")
        lines += last.actions.map { "    \($0.kind.rawValue) · \($0.name) · \($0.status.rawValue) · \($0.detail)" }
        if let before = last.freeBefore, let after = last.freeAfter {
            lines.append("  Free space on the Mac: \(orbstackSize(before)) before, \(orbstackSize(after)) after. Other programs change this too.")
        }
        let unknown = results.dropLast().flatMap(\.actions).filter { [.requested, .unknown].contains($0.status) }
        if !unknown.isEmpty { lines.append("Earlier removals without a known result: \(unknown.map(\.name).joined(separator: ", ")).") }
        return lines.joined(separator: "\n")
    }

    private static func time(_ seconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(.iso8601.year().month().day().dateSeparator(.dash)
            .time(includingFractionalSeconds: false).timeSeparator(.colon).dateTimeSeparator(.space).timeZone(separator: .colon))
    }
}
