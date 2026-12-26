// Run through verify.sh. The first argument is a report that the real lookout command saved.
// Checks saved alerts, exact routing and the separation of evidence. It opens no window and posts nothing.
import Foundation

private let first = "11111111-AAAA-4AAA-8AAA-111111111111"
private let second = "22222222-BBBB-4BBB-8BBB-222222222222"
private let gone = "33333333-CCCC-4CCC-8CCC-333333333333"

/// A sudden drop: 5 minutes between samples, but 20 hours since the previous inventory.
private let drop = """
{"now":1800000000,"free":387654321099,"level":"ok","alerts":["Free space fell by at least 10 GB within 15 minutes."],
 "id":"\(first)","previousNow":1799999700,"previousFree":400000000000,"previousScanned":1799928000,
 "finished":1800000060,"spike":true,"items":[
  {"name":"Go build cache","status":"ok","bytes":3000000000,"growth":1200000000,"comparable":true},
  {"name":"Clove clones","status":"ok","bytes":17000000000,"growth":6000000000,"comparable":true},
  {"name":"npm cache","status":"ok","bytes":900000000,"growth":0,"comparable":true},
  {"name":"New cache","status":"ok","bytes":8000000000,"growth":0,"comparable":false},
  {"name":"Docker build cache","status":"unavailable","bytes":0,"growth":0,"comparable":false},
  {"name":"Playwright browsers","status":"missing","bytes":0,"growth":0,"comparable":false}],
 "recent":{"groups":[{"name":"~/Projects/video","bytes":9000000000}],"partial":true},
 "docker":{"start":1799999400,"end":1800000030,"groups":[
  {"name":"idle","bytes":0},{"name":"small","bytes":2000000000},{"name":"build","bytes":7000000000}]}}
"""
/// The same second and text as `drop`. Only the ID and free space differ.
private let twin = """
{"now":1800000000,"free":150000000000,"level":"warning","alerts":["Free space fell by at least 10 GB within 15 minutes."],
 "id":"\(second)","previousNow":null,"previousFree":null,"previousScanned":null,"finished":1800000001,"spike":false,
 "items":[],"recent":null,"docker":null}
"""
/// The form that Lookout saved before alerts had IDs.
private let old = #"{"now":1798212061,"free":448694325248,"level":"ok","alerts":["Free space fell by at least 10 GB within 15 minutes."]}"#

/// `drop` with this Docker object. Its times match the free-space samples unless the test says otherwise.
private func docker(_ values: String, start: Int = 1_799_999_695, end: Int = 1_799_999_998) -> DiskEvent? {
    let head = drop.prefix(upTo: drop.range(of: "\"docker\":")!.lowerBound)
    return history(head + "\"docker\":{\"start\":\(start),\"end\":\(end),\(values)}}").events.first
}
private let measured = #""groups":[{"name":"web","bytes":2000000000}],"images":4000000000,"buildCache":0,"volumes":null,"#
    + #""failures":["Volumes: timed out","Container slow: timed out"],"containersAvailable":true"#

private func history(_ events: String...) -> History { .parse(Data("{\"events\":[\(events.joined(separator: ","))]}".utf8)) }

@main
@MainActor
struct ReportTests {
    static var passed = 0, failed = 0
    static func check(_ label: String, _ ok: Bool, _ detail: Any = "") {
        if ok { passed += 1 } else { failed += 1; print("FAIL: \(label) \(detail)") }
    }

    static func main() throws {
        evidence()
        dockerParts()
        olderGrowth()
        oldAlerts()
        routing()
        damagedFields()
        try files()
        if CommandLine.arguments.count > 1, CommandLine.arguments[1].hasPrefix("/") { produced(CommandLine.arguments[1]) }
        print("Report checks: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    static func evidence() {
        guard let event = history(drop).events.first else { return check("a new alert is read", false) }
        check("the drop is exact", event.drop == 12_345_678_901, event.drop as Any)
        check("the title gives the drop, rounded down", event.title == "Free space fell by 12.34 GB", event.title)
        check("the sample window is 5 minutes", event.window.hasSuffix("(5 min)"), event.window)
        check("inventory growth has its own, longer period", event.growthPeriod?.hasSuffix("(20 hr, 1 min)") == true, event.growthPeriod as Any)
        check("growth is ranked and holds no new files or unchanged items", event.growth.map(\.name) == ["Clove clones", "Go build cache"])
        check("new files hold no inventory items", event.recent?.groups == [.init(name: "~/Projects/video", bytes: 9_000_000_000)])
        check("the growth note says that growth can be older", event.growthNote != nil
            && event.growthNote != history(drop.replacing("1799928000", with: "1799999700")).events.first?.growthNote)
        check("an incomplete list says so", event.recentNote != nil
            && event.recentNote != history(drop.replacing("\"partial\":true", with: "\"partial\":false")).events.first?.recentNote)
        check("the note names a protected folder that was skipped", event.recentNote?.contains("Downloads") == true)
        let hidden = ["Docker build cache", "Playwright browsers", "New cache"]
        check("unmeasured items stay visible, each with its own reason", event.unmeasured.count == 3
            && zip(event.unmeasured, hidden).allSatisfy { $0.hasSuffix(": " + $1) }
            && Set(event.unmeasured.map { $0.prefix { $0 != ":" } }).count == 3, event.unmeasured)
        check("the general 10 GB text gives way to the exact drop", event.details.isEmpty && !event.notificationBody.contains("at least")
            && event.notificationBody.contains("12.34 GB") && event.notificationBody.contains("387.65 GB"), event.notificationBody)
        let both = history(drop.replacing("15 minutes.\"]", with: "15 minutes.\",\"Less than 200 GB free.\"]")).events.first
        check("another alert text stays beside the exact drop", both?.details == ["Less than 200 GB free."] && both?.notificationBody.contains("Less than 200 GB free.") == true)

        check("Docker growth is ranked and omits containers that did not grow", event.dockerGrowth.map(\.name) == ["build", "small"])
        check("Docker growth has its own period", event.dockerPeriod?.hasSuffix("(10 min, 30 sec)") == true, event.dockerPeriod as Any)
        check("each source stays separate", Set(event.dockerGrowth.map(\.name)).isDisjoint(with: event.growth.map(\.name) + event.recent!.groups.map(\.name)))
        let quiet = history(drop.replacing("7000000000", with: "0").replacing("2000000000", with: "0")).events.first
        let unknown = history(drop.replacing("\"docker\":", with: "\"other\":")).events.first
        check("unmeasured Docker is not the same as no growth", quiet?.dockerGap != nil && unknown?.dockerGap != nil && quiet?.dockerGap != unknown?.dockerGap)
        check("a reversed Docker period is not used", history(drop.replacing("1799999400", with: "1800000031")).events.first?.docker == nil)
        let corrupt = history(drop.replacing("7000000000", with: "-1")).events.first
        check("negative Docker growth makes the comparison unavailable", corrupt?.docker == nil && corrupt?.dockerGap == unknown?.dockerGap)

        let none = history(drop.replacing("{\"name\":\"~/Projects/video\",\"bytes\":9000000000}", with: "")).events.first
        let clean = history(drop.replacing("{\"name\":\"~/Projects/video\",\"bytes\":9000000000}", with: "").replacing("\"partial\":true", with: "\"partial\":false")).events.first
        let failedSearch = history(drop.replacing("\"recent\":{", with: "\"other\":{")).events.first
        let reasons = [none, clean, failedSearch, history(twin).events.first].compactMap { $0?.recentGap }
        check("incomplete, empty, failed and skipped searches each say something different", Set(reasons).count == 4, reasons)
        check("a listed folder leaves no gap message", event.recentGap == nil)
        for (bytes, text) in [(199_999_999_999, "199.99 GB"), (99_999_999_999, "99.99 GB"), (999_999_999, "999.9 MB"), (0, "0 bytes")] as [(Int64, String)] {
            check("\(bytes) bytes rounds down", size(bytes) == text, size(bytes))
        }
    }

    static func dockerParts() {
        guard let event = docker(measured), let saved = event.docker else { return check("an alert with Docker totals is read", false) }
        check("each Docker part keeps its exact value, and zero is not unknown",
              saved.images == 4_000_000_000 && saved.buildCache == 0 && saved.volumes == nil && saved.containersAvailable)
        check("Docker totals are listed in order, unknown ones included", event.dockerTotals.map(\.name) == ["Images", "Build cache", "Volumes"]
            && event.dockerTotals.map(\.growth) == [4_000_000_000, 0, nil], event.dockerTotals)
        check("failed measurements stay beside the good ones", event.dockerFailures == ["Volumes: timed out", "Container slow: timed out"]
            && event.dockerGrowth.map(\.name) == ["web"] && event.dockerGap == nil, event.dockerFailures)
        check("Docker growth warns about shared storage", event.dockerNote?.contains("Do not add") == true, event.dockerNote as Any)
        check("no text gives a Docker sum", ![event.notificationBody, event.title, event.dockerNote ?? ""].contains { $0.contains("6.00 GB") })
        check("the notification names no container, folder or Docker amount",
              !["web", "slow", "video", "Docker", "4.00 GB", "2.00 GB"].contains { event.notificationBody.contains($0) }, event.notificationBody)

        for (field, good) in [("images", "4000000000"), ("buildCache", "0")] {
            for wrong in ["null", "-1", "1.5", "\"1\"", "[1]", "1e300"] {
                let damaged = docker(measured.replacing("\"\(field)\":\(good)", with: "\"\(field)\":\(wrong)"))
                let value = field == "images" ? damaged?.docker?.images : damaged?.docker?.buildCache
                let other = field == "images" ? damaged?.docker?.buildCache == 0 : damaged?.docker?.images == 4_000_000_000
                check("\(field) = \(wrong) is unknown, and the rest stays", damaged?.docker != nil && value == nil && other && damaged?.dockerGrowth.count == 1)
            }
        }
        let blocked = docker(measured.replacing("Available\":true", with: "Available\":false"))
        check("unavailable containers claim no growth and keep the totals", blocked?.dockerGrowth.isEmpty == true
            && blocked?.docker?.images == 4_000_000_000 && blocked?.dockerGap != nil, blocked?.dockerGap as Any)
        let quiet = docker(measured.replacing("2000000000", with: "0"))
        let clean = docker(#""groups":[],"images":0,"buildCache":0,"volumes":0,"failures":[],"containersAvailable":true"#)
        let volumeOnly = docker(#""groups":[],"images":0,"buildCache":0,"volumes":null,"failures":["Volumes: timed out"],"containersAvailable":true"#)
        check("missing volumes leave container coverage unchanged", volumeOnly?.dockerGap == clean?.dockerGap
              && volumeOnly?.dockerFailures == ["Volumes: timed out"])
        check("no growth, partial and unavailable each say something different",
              Set([blocked, quiet, clean].map { $0?.dockerGap ?? "" }).count == 3 && clean?.dockerFailures == [])
        let nothing = docker(#""groups":[],"images":null,"buildCache":null,"volumes":null,"failures":["Docker: no earlier reading"],"containersAvailable":false"#)
        check("without a comparison there is no period, only a reason", nothing?.dockerPeriod == nil && nothing?.dockerGap != nil
            && nothing?.dockerFailures == ["Docker: no earlier reading"], nothing?.dockerPeriod as Any)
        check("a damaged failure list keeps the sizes", docker(measured.replacing("[\"Volumes: timed out\",\"Container slow: timed out\"]", with: "3"))?.dockerGrowth.count == 1)

        let before = history(drop).events.first
        check("an older Docker event keeps its containers and claims no totals", before?.dockerTotals.isEmpty == true
            && before?.dockerGrowth.count == 2 && before?.dockerFailures.count == 1, before?.dockerFailures as Any)
        check("a Docker period that starts five minutes early is separate from the drop", before?.dockerIsNearSample == false)
        for (start, end, near) in [(0, 0, true), (-30, 0, true), (30, 0, true), (-31, 0, false), (31, 0, false),
                                   (0, -30, true), (0, 30, true), (0, -31, false), (0, 31, false)] {
            let event = docker(measured, start: 1_799_999_700 + start, end: 1_800_000_000 + end)
            check("a Docker period moved by \(start) and \(end) seconds is near: \(near)", event?.dockerIsNearSample == near)
            check("a Docker period moved by \(start) and \(end) seconds keeps its own time", event?.dockerPeriod
                == period(Date(timeIntervalSince1970: Double(1_799_999_700 + start)), Date(timeIntervalSince1970: Double(1_800_000_000 + end))))
        }
    }

    /// Growth since an inventory from 20 hours ago must not look like the cause of a drop in 5 minutes.
    static func olderGrowth() {
        let growth = "Clove clones grew by at least 5 GB since the last inventory."
        let text = drop.replacing("15 minutes.\"]", with: "15 minutes.\",\"\(growth)\",\"Less than 200 GB free.\"]")
        guard let event = history(text).events.first else { return check("a drop with older growth is read", false) }
        check("older growth is not a detail of the drop", event.title == "Free space fell by 12.34 GB" && event.details == ["Less than 200 GB free."], event.details)
        let body = event.notificationBody
        if let older = body.range(of: "Clove clones"), let free = body.range(of: "387.65 GB is free") {
            check("the notification puts older growth last, with its own period", free.upperBound < older.lowerBound && body.contains("20 hr"), body)
        } else {
            check("the notification keeps the free space and the older growth", false, body)
        }
        check("older growth stays in the inventory section", event.growth.first?.name == "Clove clones" && event.unlistedOlderAlerts.isEmpty)
        let unlisted = history(text.replacing("\"growth\":6000000000", with: "\"growth\":0")).events.first
        check("an older alert without an inventory row is still shown", unlisted?.unlistedOlderAlerts == [growth], unlisted?.unlistedOlderAlerts as Any)
        let recent = history(text.replacing("1799928000", with: "1799999700")).events.first
        check("growth from the same period stays a detail", recent?.details.contains(growth) == true && recent?.notificationBody.contains("Separately") == false)
    }

    static func oldAlerts() {
        guard let event = history(old).events.first else { return check("an old alert is read", false) }
        check("an old alert keeps its text and free space", event.alerts == ["Free space fell by at least 10 GB within 15 minutes."] && event.remaining == "448.69 GB · Normal", event.remaining)
        check("an old alert invents no drop, window or period", event.drop == nil && event.change == "Not recorded"
            && event.window == "Not recorded" && event.growthPeriod == nil && event.growth.isEmpty)
        check("an old alert claims no source", event.recent == nil && event.items == nil && event.docker == nil && event.dockerGrowth.isEmpty)
        check("one message replaces the missing facts of an old alert only", event.legacyNote != nil && history(drop).events.first?.legacyNote == nil)
        check("an old alert keeps its text in the notification and window", event.notificationBody.contains(event.alerts[0]) && event.title == event.alerts[0])
        let same = history(old, old, old).events
        check("equal old alerts stay separate rows", same.count == 3 && Set(same.map(\.key)).count == 3)
    }

    static func routing() {
        var saved = history(old, drop, twin)
        let reports = Reports { saved }
        func shownID() -> String? { if case .event(let event) = reports.shown { event.id } else { nil } }

        reports.show(id: first)
        check("an ID opens its own alert, not the newest", shownID() == first)
        reports.show(id: second)
        check("another alert from the same second opens by its ID", shownID() == second)
        reports.show(id: first.lowercased())
        check("the letter case of an ID does not matter", shownID() == first)
        reports.showLatest()
        check("opening the app keeps the alert from a notification", shownID() == first)
        saved = history(twin)
        reports.reload()
        check("a shown alert survives its removal from history", shownID() == first)
        for id in [gone, first, "", "newest", "\(second) "] {
            reports.show(id: id)
            check("an unknown ID '\(id)' shows no other alert", reports.shown == .missing, reports.shown)
        }
        reports.reload()
        reports.showLatest()
        check("activation and reopening keep the missing message, and the list keeps the saved alerts",
              reports.shown == .missing && reports.history.events.map(\.id) == [second])
        reports.permission = .denied
        reports.show(id: second)
        check("denied notifications do not stop a report from opening", shownID() == second && reports.permission == .denied)
        reports.show(id: gone)
        reports.selection = saved.events.first?.key
        check("the list still works after a missing alert", shownID() == second)
        for state in [History.absent, .unreadable, .events([])] {
            saved = state
            let empty = Reports { saved }
            empty.showLatest()
            check("\(state): opening the app shows nothing", empty.shown == .nothing && empty.history == state)
            empty.show(id: first)
            check("\(state): a notification reports a missing alert", empty.shown == .missing)
        }
        saved = history(old, drop, twin)
        let fresh = Reports { saved }
        fresh.showLatest()
        check("without a notification, the newest alert opens", fresh.selection == second)
    }

    /// Replaces each field with each wrong value. Only a bad time or text may hide the alert, and never its neighbor.
    static func damagedFields() {
        let wrong: [Any] = [NSNull(), "x", -1, 1.5, true, [1], ["a": 1], 1e300]
        let base = try! JSONSerialization.jsonObject(with: Data(drop.utf8)) as! [String: Any]
        for field in base.keys.sorted() {
            for value in wrong {
                var event = base
                event[field] = value
                let text = String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self)
                let events = history(text, twin).events
                let label = "\(field) = \(value)"
                check("\(label): the next alert stays", events.first?.id == second)
                if field != "now" && field != "alerts" { check("\(label): the alert stays", events.count == 2) }
                guard events.count == 2 else { continue }
                if field.hasPrefix("previous"), !(value is Double) {
                    check("\(label): no drop is claimed", events[1].drop == nil && events[1].window == "Not recorded")
                }
                if field == "items" { check("\(label): no growth is claimed", events[1].growth.isEmpty && events[1].growthGap != nil) }
                if field == "recent" { check("\(label): no files are claimed", events[1].recent == nil && events[1].recentGap != nil) }
                if field == "docker" { check("\(label): no container is claimed", events[1].docker == nil && events[1].dockerGrowth.isEmpty) }
                if field == "id" { check("\(label): the alert cannot be routed to", events[1].id == nil) }
            }
        }
        let future = history(drop.replacing("1799999700", with: "1800000001")).events.first
        check("a previous sample from the future is not used", future != nil && future?.previous == nil)
    }

    static func files() throws {
        let top = NSTemporaryDirectory() + "lookout-report-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: top, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: top) }
        func load(_ name: String, _ text: String) throws -> History {
            try Data(text.utf8).write(to: URL(fileURLWithPath: "\(top)/\(name)"))
            return .load("\(top)/\(name)")
        }
        check("a missing file is absent", History.load(top + "/none") == .absent)
        check("a good file is read", try load("good", "{\"events\":[\(drop)]}").events.count == 1)
        check("a report without history has no alerts", try load("first", "{\"now\":1}") == .events([]))
        for (name, text) in [("empty", ""), ("cut", "{\"events\":[" + drop), ("double", "{\"events\":[]} {\"events\":[]}"), ("array", "[]"), ("text", "{\"events\":\"x\"}")] {
            check("\(name): damage is unreadable, not empty", try load(name, text) == .unreadable)
        }
        check("an oversized file is refused", try load("large", String(repeating: " ", count: 8_000_001)) == .unreadable)
        try FileManager.default.createSymbolicLink(atPath: top + "/link", withDestinationPath: top + "/good")
        check("a link is refused", History.load(top + "/link") == .unreadable)
        check("a folder is refused", History.load(top) == .unreadable)
        mkfifo(top + "/pipe", 0o600)
        check("a pipe is refused without waiting", History.load(top + "/pipe") == .unreadable)
    }

    /// verify.sh made this file with the real command: 400 GB, then 380 GB after 300 seconds.
    static func produced(_ path: String) {
        let events = History.load(path).events
        guard events.count == 2 else { return check("the app reads both alerts from the real command", false, events) }
        check("the app reads both alerts from the real command", true)
        check("real alerts have IDs that open them", events.allSatisfy { event in event.id.map { History.load(path).event(id: $0) == event } ?? false })
        check("the real drop is exact", events[0].drop == 20_000_000_000 && events[0].window.hasSuffix("(5 min)"), events[0].change)
        check("the real new files arrive", events[0].recent == .init(groups: [.init(name: "~/new", bytes: 5)], partial: false), events[0].recent as Any)
        check("the real inventory arrives", events[0].growth.map(\.name) == ["cache"])
        check("real Docker growth arrives, with a new container and without an unchanged one", events[0].docker?.groups
            == [.init(name: "new", bytes: 7_000_000_000), .init(name: "old", bytes: 2_000_000_000)], events[0].docker as Any)
        check("real Docker totals arrive, and the category that failed before stays unknown", events[0].docker?.images == 2_500_000_000
            && events[0].docker?.buildCache == 0 && events[0].docker?.volumes == nil && events[0].docker?.containersAvailable == true, events[0].docker as Any)
        check("the real report names the volumes and the container that failed", events[0].dockerFailures.contains { $0.contains("Volumes") }
            && events[0].dockerFailures.contains { $0.contains("stuck") }, events[0].dockerFailures)
        check("a first real Docker reading claims no growth", events[1].dockerGrowth.isEmpty && events[1].dockerGap != nil
            && events[1].dockerTotals.allSatisfy { $0.growth == nil } && events[1].dockerPeriod == nil && !events[1].dockerFailures.isEmpty)
        check("the first real alert has no previous sample", events[1].previous == nil && events[1].recent == nil)
    }
}
