// The report window. It reads saved alerts only: it never scans, and it knows nothing about notifications.
import AppKit
import SwiftUI

enum Permission { case unknown, allowed, undecided, denied }

@MainActor
final class Reports: ObservableObject {
    enum Shown: Equatable { case nothing, event(DiskEvent), missing }

    @Published private(set) var history = History.absent
    /// A shown alert stays on screen even if the history drops it later. Saved alerts never change.
    @Published private(set) var shown = Shown.nothing
    @Published var permission = Permission.unknown
    var fixPermission: () -> Void = {}
    private let load: () -> History

    init(load: @escaping () -> History = { History.load() }) { self.load = load }

    func reload() { history = load() }

    /// Shows the alert that a notification named, or says that it is gone.
    func show(id: String) {
        reload()
        shown = history.event(id: id).map(Shown.event) ?? .missing
    }

    /// Shows the newest alert, unless something is already shown.
    func showLatest() {
        reload()
        if shown == .nothing, let event = history.events.first { shown = .event(event) }
    }

    var selection: String? {
        get { if case .event(let event) = shown { event.key } else { nil } }
        set { if let event = history.events.first(where: { $0.key == newValue }) { shown = .event(event) } }
    }
}

@MainActor
func makeReportWindow(_ reports: Reports) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = "Lookout Disk Reports"
    window.contentView = NSHostingView(rootView: ReportsView(reports: reports))
    window.contentMinSize = NSSize(width: 640, height: 400)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.center()
    return window
}

struct ReportsView: View {
    @ObservedObject var reports: Reports

    var body: some View {
        VStack(spacing: 0) {
            if reports.permission == .denied || reports.permission == .undecided { permission }
            HStack(spacing: 0) {
                list.frame(width: 230)
                Divider()
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var permission: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Disk alert notifications are off. Alerts are still saved here.", systemImage: "bell.slash")
                Spacer()
                Button(reports.permission == .denied ? "Open Settings" : "Allow Notifications", action: reports.fixPermission)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()
        }
    }

    private var list: some View {
        List(reports.history.events, id: \.key, selection: $reports.selection) { event in
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).lineLimit(2)
                Text(event.now, format: .dateTime.day().month().year().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 3)
            .accessibilityElement(children: .combine)
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Saved disk alerts")
    }

    @ViewBuilder private var detail: some View {
        switch reports.shown {
        case .event(let event):
            // A new identity returns the scroll position to the top.
            EventView(event: event).id(event.key)
        case .missing:
            if reports.history == .unreadable {
                unreadable
            } else {
                empty("Report No Longer Saved", "clock.arrow.circlepath",
                      "Lookout keeps the 50 newest disk alerts. The alert from this notification is not among them.")
            }
        case .nothing:
            switch reports.history {
            case .events(let events) where !events.isEmpty: empty("No Alert Selected", "list.bullet", "Select an alert to see its report.")
            case .events: empty("No Disk Alerts", "checkmark.circle", "Lookout has not saved any disk alerts.")
            case .absent: empty("No Disk Report Yet", "internaldrive", "The Lookout disk job has not saved a report.")
            case .unreadable: unreadable
            }
        }
    }

    private var unreadable: some View {
        empty("Cannot Read Disk Reports", "exclamationmark.triangle", "Lookout could not read " + History.file + ".")
    }

    private func empty(_ title: String, _ image: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: image, description: Text(text))
    }
}

struct EventView: View {
    let event: DiskEvent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(event.now, format: .dateTime.weekday(.wide).day().month(.wide).year().hour().minute())
                        .foregroundStyle(.secondary)
                    ForEach(Array(event.details.enumerated()), id: \.offset) { Text($0.element).padding(.top, 4) }
                }
                VStack(alignment: .leading, spacing: 7) {
                    fact("Free space left", event.remaining)
                    if event.legacyNote == nil {
                        fact("Change", event.change)
                        fact("Measured", event.window)
                    }
                }
                if let note = event.legacyNote { gap(note) } else { evidence }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
    }

    /// Changes from the same period as the free-space change come first. Other periods stay apart, below a line.
    @ViewBuilder private var evidence: some View {
        let dockerFirst = event.dockerLargest > (event.recent?.groups.map(\.bytes).max() ?? 0)
        if let title = event.matchedTitle { heading(title) }
        if dockerFirst, event.dockerIsNearSample { docker }
        files
        if !dockerFirst, event.dockerIsNearSample { docker }
        if !event.inventoryIsOlder { inventory }
        if event.inventoryIsOlder || !event.dockerIsNearSample {
            Divider()
            heading("Over a different period")
            if !event.dockerIsNearSample { docker }
            if event.inventoryIsOlder { inventory }
        }
    }

    private var files: some View {
        section("New files by folder", event.previous != nil && event.recent != nil ? event.window : nil) {
            gap(event.recentGap)
            rows((event.recent?.groups ?? []).map { ($0.name, size($0.bytes), nil) })
            note(event.recentNote)
        }
    }

    private var inventory: some View {
        section("Growth since the previous inventory", event.growthPeriod) {
            note(event.growthNote)
            gap(event.growthGap)
            ForEach(event.unlistedOlderAlerts, id: \.self) { Text($0) }
            rows(event.growth.map { ($0.name, "+" + size($0.growth), size($0.bytes) + " in total") })
            ForEach(event.unmeasured, id: \.self) { note($0) }
        }
    }

    private var docker: some View {
        section("Docker growth", event.dockerPeriod) {
            if !event.dockerTotals.isEmpty {
                rows(event.dockerTotals.map { total in
                    (total.name, total.growth.map { $0 > 0 ? "+" + size($0) : "No growth" } ?? "Not available", nil)
                })
            }
            if event.docker != nil { subheading("Running containers") }
            gap(event.dockerGap)
            rows(event.dockerGrowth.map { ($0.name, "+" + size($0.bytes), nil) })
            note(event.dockerNote)
            let failures = event.dockerFailures
            if !failures.isEmpty {
                subheading("Missing measurements")
                ForEach(failures.indices.prefix(10), id: \.self) { note(failures[$0]) }
                if failures.count > 10 {
                    DisclosureGroup("More missing measurements (\(failures.count - 10))") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(failures.indices.dropFirst(10), id: \.self) { note(failures[$0]) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private func subheading(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.medium)).padding(.top, 4).accessibilityAddTraits(.isHeader)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(value).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func section(_ title: String, _ period: String?, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let period { Text(period).font(.subheadline).foregroundStyle(.secondary) }
            }
            content()
        }
    }

    private func rows(_ rows: [(name: String, amount: String, detail: String?)]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider() }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                    Spacer(minLength: 0)
                    if let detail = row.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    Text(row.amount).fontWeight(.medium).frame(minWidth: 84, alignment: .trailing)
                }
                .monospacedDigit()
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private func gap(_ text: String?) -> some View {
        if let text { Text(text).foregroundStyle(.secondary) }
    }

    @ViewBuilder private func note(_ text: String?) -> some View {
        if let text { Text(text).font(.subheadline).foregroundStyle(.secondary) }
    }
}
