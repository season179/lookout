// `lookout orbstack`: preview, status and choices as text or JSON, and the daily check that the disk job starts.
import Foundation

private let help = """
    Usage: lookout orbstack COMMAND

      preview [--json]            Show what a check would remove, keep and skip now. Changes nothing.
      status [--json]             Show the setting, your holds and the last checks. Does not contact Docker.
      enable                      Turn on the daily check for this OrbStack engine. It is off by default.
      disable                     Turn it off. When this returns, Lookout starts no more removals.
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
            return [report.settings, report.state].allSatisfy(["none", "ok"].contains) ? 0 : 1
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
            complain("Cleanup is stopped. Move \(OrbstackStore.path(name)) to another name. Then add your holds again with lookout orbstack keep. "
                + "Run lookout orbstack enable only after that, because the first check can follow within minutes.")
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

/// One removal holds the lock for up to 10 seconds of reading, 10 for the request and 3 to look up a lost reply.
private let lockWait = 40.0

private func enable() throws {
    let runner = OrbstackRunner(.live, engine: nil)
    try runner.identify()
    try OrbstackStore.prepare()
    let changed = try OrbstackStore.locked(OrbstackStore.checkLock, wait: 2) {
        try OrbstackStore.locked(OrbstackStore.settingsLock, wait: lockWait) {
            let trust = try OrbstackTrust(.live), clock = orbstackClock()
            var settings = trust.settings
            let other = settings.engine != nil && settings.engine != runner.info?.ID
            if settings.enabled, !other, trust.doubt == nil { return false }
            if trust.damaged { try OrbstackStore.setAside(OrbstackStore.stateFile) }
            // Evidence of shared use stays. Times start again. The setting comes last, so a failure leaves it off.
            try OrbstackStore.save(OrbstackState(after: trust.state, lost: other, at: clock).fitting(), OrbstackStore.stateFile)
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
    var wasOn = false, info = stat()
    // Without the folder there is no setting. Otherwise wait for a command or a removal that is under way, then look.
    if lstat(OrbstackStore.directory.path, &info) == 0 || errno != ENOENT {
        try change { (wasOn, $0.enabled) = ($0.enabled, false) }
    }
    print(wasOn ? "Automatic cleanup is off. Your holds stay." : "Automatic cleanup is already off.")
}

/// Waits for a removal that is under way, so the change is complete when the command returns.
private func change(_ body: (inout OrbstackSettings) throws -> Void) throws {
    try OrbstackStore.prepare()
    try OrbstackStore.locked(OrbstackStore.settingsLock, wait: lockWait) {
        let old = try OrbstackStore.settings() ?? OrbstackSettings()
        var settings = old
        try body(&settings)
        if settings != old { try OrbstackStore.save(settings, OrbstackStore.settingsFile) }
    }
}

private func hold(_ kind: OrbstackHold.Kind, _ value: String) throws {
    guard orbstackIsName(value), kind != .run || UUID(uuidString: value) != nil else {
        throw OrbstackProblem.stop("\(kind == .run ? "A run must be a UUID" : "This is not a valid name or ID").")
    }
    // UUIDs ignore case, so one run has one hold.
    var id = kind == .run ? value.lowercased() : value, name = id, run: String?, offline = false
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
            offline = true
        }
    }
    var runs: [String] = [], reused = false
    try change { settings in
        // Only `unkeep` ends a protection. A hold keeps the run that it has, and a name that a new run uses gets a second hold.
        let old = settings.keep.indices.filter { settings.keep[$0].kind == kind && settings.keep[$0].id == id }
        let same = run == nil ? old.first : old.first { settings.keep[$0].run?.lowercased() == run?.lowercased() } ?? old.first { settings.keep[$0].run == nil }
        if let same {
            let hold = settings.keep[same]
            if offline { name = hold.name }
            settings.keep[same] = OrbstackHold(kind: kind, id: id, name: name, run: hold.run ?? run, since: hold.since)
        } else {
            guard settings.keep.count < 500 else { throw OrbstackProblem.stop("Lookout can keep 500 holds. End one first.") }
            settings.keep.append(OrbstackHold(kind: kind, id: id, name: name, run: run, since: Int(Date().timeIntervalSince1970)))
            reused = !old.isEmpty
        }
        runs = settings.keep.filter { $0.kind == kind && $0.id == id }.compactMap(\.run)
    }
    if offline {
        print(runs.isEmpty ? "OrbStack is not available, so Lookout could not read the test run. The rest of the run is protected only while this \(kind.rawValue) exists."
            : "OrbStack is not available. Your earlier hold stays as it was.")
    }
    if reused { print("An earlier \(kind.rawValue) with this name was in another test run. That run stays protected too.") }
    print("Kept: \(kind.rawValue) \(name)\(runs.isEmpty ? "" : " and " + runText(runs)).")
    print("End this protection: lookout orbstack unkeep \(kind.rawValue) \(id)")
}

private func runText(_ runs: [String]) -> String { "test run\(runs.count == 1 ? "" : "s") " + runs.joined(separator: ", ") }

private func release(_ kind: OrbstackHold.Kind, _ value: String) throws {
    guard orbstackIsName(value) else { throw OrbstackProblem.stop("This is not a valid name or ID.") }
    var runs: [String] = []
    try change { settings in
        let all = settings.keep, before = all.count
        defer { runs = all.filter { !settings.keep.contains($0) }.compactMap(\.run) }
        settings.keep.removeAll { $0.kind == kind && ($0.id == value || (kind == .run && $0.id.lowercased() == value.lowercased())) }
        if settings.keep.count == before {
            // Two holds can share a name after a container is created again.
            guard settings.keep.filter({ $0.kind == kind && $0.name == value }).count == 1 else {
                throw OrbstackProblem.stop("No single hold matches. See lookout orbstack status for the IDs.")
            }
            settings.keep.removeAll { $0.kind == kind && $0.name == value }
        }
    }
    print("The hold on \(kind.rawValue) \(value) has ended.\(runs.isEmpty ? "" : " It also covered \(runText(runs)).")")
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
        let result = try OrbstackStore.locked(OrbstackStore.checkLock, wait: 0) { try OrbstackRunner.daily(.live) }
        guard let result, result.outcome != .complete else { return 0 }
        result.problems.forEach(complain)
        return 1
    } catch OrbstackStore.Failure.busy { return 0 } catch {
        complain((error as? OrbstackProblem)?.text ?? error.localizedDescription)
        return 1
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

    /// Makes the same reading and decisions as the daily check, with the same saved files.
    static func read(_ host: OrbstackHost = .live) -> Self {
        var preview = Self()
        var trust: OrbstackTrust?, block: OrbstackVerdict?, problems: [String] = []
        do {
            trust = try OrbstackTrust(host)
            if let doubt = trust?.doubt {
                problems.append(doubt)
                if trust?.settings.enabled == true { block = .wait("start-over", doubt + " The next check removes nothing and waits a day.") }
            }
        } catch {
            problems.append((error as? OrbstackProblem)?.text ?? error.localizedDescription)
            block = .protect("settings", "Lookout cannot read its saved files, so a check removes nothing.")
        }
        let settings = trust?.settings ?? OrbstackSettings()
        preview.enabled = settings.enabled
        let runner = OrbstackRunner(host, engine: nil, state: trust?.state)
        problems.forEach(runner.note)
        do {
            var found = try runner.read(holds: settings.keep)
            if let info = runner.info { preview.engine = Engine(id: info.ID, docker: orbstackName(info.ServerVersion)) }
            if let engine = settings.engine, engine != runner.info?.ID {
                block = .protect("other-engine", "You turned cleanup on for another OrbStack engine. Run lookout orbstack enable to choose this one.")
                runner.note(block!.text)
            }
            found.block = block
            let verdicts = found.decisions()
            func item(_ kind: OrbstackHold.Kind, _ id: String, _ name: String, _ run: String?, _ verdict: OrbstackVerdict, _ bytes: Int?) -> Item {
                Item(kind: kind, id: id, name: name, run: run.flatMap { UUID(uuidString: $0) == nil ? nil : $0 },
                     action: verdict.action, code: verdict.code, reason: verdict.text, bytes: bytes)
            }
            if let volumes = found.volumes {
                let sizes = volumes.isEmpty ? [:] : runner.sizes()
                preview.volumes = zip(volumes, verdicts.volumes).map { item(.volume, orbstackName($0.Name), orbstackName($0.Name), $0.run, $1, sizes[$0.Name]) }
            }
            do { preview.images = try runner.images() } catch let problem as OrbstackProblem { runner.note(problem.text) }
            do { preview.builder = try runner.builder() } catch let problem as OrbstackProblem { runner.note(problem.text) }
            preview.containers = zip(found.rows, verdicts.containers).map { item(.container, $0.Id, $0.name, $0.run, $1, $1 == .remove ? runner.size(of: $0.Id) : nil) }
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
        case .partial: lines = ["OrbStack cleanup preview: PARTIAL. Read the problems below before you use this list. Nothing was changed."]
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
            lines.append("  Ready to remove: \(go.count)." + (go.isEmpty ? "" : known.isEmpty ? " Size unknown."
                : " Docker's estimate: \(orbstackSize(orbstackSum(known)))" + (known.count < go.count ? ", without \(go.count - known.count) of unknown size." : ".")))
            lines += Self.list(go) { "\($0.name) · \($0.id)" }
            if !go.isEmpty {
                lines.append(enabled ? "  The next check removes \(go.count == 1 ? "this" : "these") if nothing changes. To keep one: lookout orbstack keep \(one) NAME"
                    : "  Cleanup is off, so nothing removes \(go.count == 1 ? "this" : "these"). To turn it on: lookout orbstack enable")
            }
            let waiting = pick(.wait)
            if !waiting.isEmpty { lines += ["  Waiting: \(waiting.count)."] + Self.list(waiting) { "\($0.name) · \($0.reason)" } }
            let kept = pick(.protect), ordinary: Set = ["active", "reserved", "referenced"]
            lines.append("  Protected: \(kept.count)" + (kept.isEmpty ? "." : ": " + orbstackReasons(Dictionary(kept.map { ($0.code, 1) }, uniquingKeysWith: +)) + "."))
            lines += Self.list(kept.filter { !ordinary.contains($0.code) }) { "\($0.name) · \($0.reason)" }
            let review = pick(.review)
            if !review.isEmpty {
                lines.append("  For you to review once: \(count(review.count)) not in use and without a Lookout label. Lookout never removes these.")
                lines += Self.list(review) { $0.kind == .container ? "\($0.id.prefix(12)) · \($0.name)" : $0.name }
                lines.append("    To look at one: docker --context orbstack \(one) inspect NAME")
            }
        }
        lines.append("")
        if let images {
            lines.append("Images: \(images.count) marked as disposable, 0 ready to remove." + (images.isEmpty ? "" : " " + images[0].reason))
            lines += Self.list(images) { "\($0.name) · \($0.id.prefix(12)) · skipped" }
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

/// Counts by code in plain words, the largest first.
func orbstackReasons(_ counts: [String: Int]) -> String {
    let words = [
        "active": "running or paused", "reserved": "created but not started", "referenced": "in use", "unmarked": "without a Lookout label",
        "recent": "too recent", "held": "kept by you", "keep-label": "with a keep or debug label", "run-protected": "in a test run that must stay",
        "run-recent": "in a recent test run", "run-exists": "with containers left", "watching": "not watched for 24 hours yet", "shared": "used by another run",
        "next-check": "over the limit of one check", "inherited": "with labels from the image", "restarts": "with a restart policy",
        "auto-remove": "removed by Docker itself", "history": "from before a lost record", "other-engine": "on an engine that you did not choose",
    ]
    let plain = Dictionary(counts.map { (words[$0.key] ?? "unclear", $0.value) }, uniquingKeysWith: +)
    return plain.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
}

func orbstackSize(_ bytes: Int) -> String {
    bytes > 0 && bytes < 10_000_000 ? "less than 0.01 GB" : String(format: "%.2f GB", Double(bytes) / 1e9)
}

// MARK: - Status

struct OrbstackReport: Encodable {
    var version = 1
    var enabled = false
    var settings = "none", state = "none"  // none, ok, damaged or unreadable. The state can also be missing.
    var running = false
    var engine: String?
    var keep: [OrbstackHold] = []
    var due: Int?
    var results: [OrbstackResult] = []  // The newest is last.
    var problems: [String] = []

    static func read() -> Self {
        var report = Self()
        func word(_ error: Error) -> String { if case OrbstackStore.Failure.damaged = error { "damaged" } else { "unreadable" } }
        do {
            if let found = try OrbstackStore.settings() {
                (report.enabled, report.engine, report.keep, report.settings) = (found.enabled, found.engine, found.keep, "ok")
            }
        } catch {
            report.settings = word(error)
            report.problems.append(error.localizedDescription + " Automatic cleanup cannot run.")
        }
        do {
            if let found = try OrbstackStore.state() {
                (report.due, report.results, report.state) = (report.enabled ? found.due : nil, found.results, "ok")
                report.running = OrbstackStore.isLocked(OrbstackStore.checkLock)
                for index in report.results.indices where report.results[index].outcome == .running && !(report.running && index == report.results.count - 1) {
                    report.results[index].outcome = .interrupted
                }
            } else if report.enabled {
                report.state = "missing"
                report.problems.append("The record of earlier checks is missing. The next check removes nothing and waits a day.")
            }
        } catch {
            report.state = word(error)
            report.problems.append(error.localizedDescription)
        }
        if report.enabled, let note = jobNote() { report.problems.append(note) }
        return report
    }

    var text: String {
        var lines = ["Automatic cleanup of labeled OrbStack test resources is \(["damaged", "unreadable"].contains(settings) ? "stopped" : enabled ? "on" : "off")."]
        lines += problems.map { "  Problem: " + $0 }
        if let due { lines.append("Next check: \(running ? "running now" : due <= Int(Date().timeIntervalSince1970) ? "with the next disk scan" : "after " + Self.time(due)).") }
        lines.append("Holds: \(keep.count).")
        lines += keep.map { "  \($0.kind.rawValue) · \($0.name) · \($0.id)" + ($0.run.map { " · run " + $0 } ?? "") }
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
        let removed = last.actions.filter { $0.status == .removed }, known = removed.compactMap(\.bytes)
        lines.append("  Removed: \(removed.count)." + (removed.isEmpty ? "" : known.isEmpty ? " Size unknown."
            : " Docker's estimate before removal: \(orbstackSize(orbstackSum(known)))" + (known.count < removed.count ? ", without \(removed.count - known.count) of unknown size." : ".")))
        lines += last.actions.map { "    \($0.kind.rawValue) · \($0.name) · \($0.status.rawValue) · \($0.detail)" }
        for kind in ["container", "volume"] {
            let counts = last.counts.filter { $0.key.hasPrefix(kind + "-") && $0.key != kind + "-eligible" }
            if counts.isEmpty { continue }
            lines.append("  \(kind.capitalized)s that stayed: " + orbstackReasons(Dictionary(uniqueKeysWithValues: counts.map { (String($0.key.dropFirst(kind.count + 1)), $0.value) })) + ".")
        }
        lines += last.stayed.prefix(10).map { "    \($0.kind.rawValue) · \($0.name) · \($0.reason)" }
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
