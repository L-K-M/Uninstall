import AppKit
import Foundation
import Observation

func lastOpenedLabel(_ date: Date, now: Date = Date()) -> String {
    let seconds = now.timeIntervalSince(date)
    switch seconds {
    case ..<0: return date.formatted(date: .abbreviated, time: .omitted)
    case ..<60: return "Just now"
    case ..<3_600: return countLabel(Int(seconds / 60), "min")
    case ..<86_400: return countLabel(Int(seconds / 3_600), "hr")
    case ..<604_800: return countLabel(Int(seconds / 86_400), "day")
    default: return date.formatted(date: .abbreviated, time: .omitted)
    }
}

private func countLabel(_ count: Int, _ unit: String) -> String {
    "\(count) \(unit)\(count == 1 ? "" : "s") ago"
}

/// Whether an app matches a search term. Matches the display name, the bundle
/// identifier and the install path, so "utili" finds everything under
/// /Applications/Utilities.
func appMatchesSearchTerm(_ app: InstalledApp, _ term: String, homePath: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
    let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return true }
    return app.name.localizedStandardContains(trimmed)
        || app.bundleIdentifier?.localizedStandardContains(trimmed) == true
        || app.url.path.localizedStandardContains(trimmed)
        || displayedPath(app.url, homePath: homePath).localizedStandardContains(trimmed)
}

/// Caches the bundle icons the table renders.
///
/// `NSWorkspace.icon(forFile:)` is synchronous and is called once per cell render, so
/// without a cache every observable change to the scan re-resolves the icon of every
/// visible row.
@MainActor
enum IconCache {
    private static let storage: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 768
        return cache
    }()

    /// The icon at a nominal size in points. Workspace icons report 32 pt, and
    /// SwiftUI renders an `NSImage` at its nominal size before scaling it, so a
    /// tile or the bed asks for a larger size to stay sharp. The copy shares the
    /// original's representations.
    static func icon(for url: URL, points: CGFloat = 32) -> NSImage {
        let key = "\(Int(points))|\(url.path)" as NSString
        if let cached = storage.object(forKey: key) { return cached }
        let base = NSWorkspace.shared.icon(forFile: url.path)
        let icon = base.size.width == points ? base : (base.copy() as? NSImage ?? base)
        icon.size = NSSize(width: points, height: points)
        storage.setObject(icon, forKey: key)
        return icon
    }

    static func clear() {
        storage.removeAllObjects()
    }
}

/// A row the table renders.
///
/// This is a class rather than a struct so that completing one app's measurement
/// invalidates only that row. With a struct inside `AppModel.rows`, writing
/// `rows[index].footprint` mutates the whole array, and SwiftUI rebuilds every cell —
/// including re-resolving every app icon — for each of the ~30 measurements in a scan.
@Observable
final class AppRow: Identifiable {
    let id: String
    let app: InstalledApp

    var observedLaunch: Date?
    var footprint: AppFootprint?
    var hasOtherInstallations = false

    init(app: InstalledApp, observedLaunch: Date?, hasOtherInstallations: Bool) {
        self.id = app.id
        self.app = app
        self.observedLaunch = observedLaunch
        self.hasOtherInstallations = hasOtherInstallations
    }

    var name: String { app.name }

    var lastOpened: Date? {
        let creation = Date(timeIntervalSince1970: Double(app.identity.createdSeconds))
        let spotlight = app.lastOpened.flatMap { $0 >= creation ? $0 : nil }
        guard let observedLaunch else { return spotlight }
        return max(observedLaunch, spotlight ?? .distantPast)
    }

    var lastOpenedSortValue: Date { lastOpened ?? .distantPast }
    var totalSortValue: Int64 { footprint?.totalBytes ?? 0 }
}

private enum SortColumn: String {
    case size
    case lastOpened
    case name

    func comparator(order: SortOrder) -> KeyPathComparator<AppRow> {
        switch self {
        case .size: KeyPathComparator(\AppRow.totalSortValue, order: order)
        case .lastOpened: KeyPathComparator(\AppRow.lastOpenedSortValue, order: order)
        case .name: KeyPathComparator(\AppRow.name, order: order)
        }
    }

    static func load() -> [KeyPathComparator<AppRow>] {
        let defaults = UserDefaults.standard
        guard let value = defaults.string(forKey: "sortColumn"), let column = Self(rawValue: value) else {
            return [.init(\AppRow.totalSortValue, order: .reverse)]
        }
        return [column.comparator(order: defaults.bool(forKey: "sortDescending") ? .reverse : .forward)]
    }

    static func save(_ order: [KeyPathComparator<AppRow>]) {
        guard let first = order.first else { return }
        let column: Self
        if first.keyPath == \AppRow.totalSortValue {
            column = .size
        } else if first.keyPath == \AppRow.lastOpenedSortValue {
            column = .lastOpened
        } else if first.keyPath == \AppRow.name {
            column = .name
        } else {
            return
        }
        UserDefaults.standard.set(column.rawValue, forKey: "sortColumn")
        UserDefaults.standard.set(first.order == .reverse, forKey: "sortDescending")
    }
}

/// Which related items move to the Trash along with an app.
///
/// Kept as a plain value type so the selection rules can be tested without a view.
/// An item is selected when it can be removed, the row allows related removal at all
/// (a duplicate install or a protected app never does), and either the user checked it
/// or the user has never decided and its category is selected by default.
struct RelatedSelection {
    var allowsRelatedRemoval: Bool
    var items: [RelatedItem]
    var checked: Set<String>
    var unchecked: Set<String>
    var partialApprovals: Set<String>

    init(allowsRelatedRemoval: Bool, items: [RelatedItem],
         checked: Set<String> = [], unchecked: Set<String> = [], partialApprovals: Set<String> = []) {
        self.allowsRelatedRemoval = allowsRelatedRemoval
        self.items = items
        self.checked = checked
        self.unchecked = unchecked
        self.partialApprovals = partialApprovals
    }

    var selectedIDs: Set<String> {
        guard allowsRelatedRemoval else { return [] }
        return Set(items.filter { item in
            guard item.canRemove else { return false }
            if item.requiresExplicitSelection { return partialApprovals.contains(item.id) }
            return checked.contains(item.id) || (!unchecked.contains(item.id) && item.category.selectedByDefault)
        }.map(\.id))
    }

    var selectedBytes: Int64 {
        let selected = selectedIDs
        return items.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.usage.bytes }
    }

    /// Whether every selected item was measured completely.
    var isComplete: Bool {
        let selected = selectedIDs
        return items.filter { selected.contains($0.id) }.allSatisfy(\.usage.isComplete)
    }

    func selecting(_ item: RelatedItem) -> RelatedSelection {
        var copy = self
        if item.requiresExplicitSelection {
            copy.partialApprovals.insert(item.id)
        } else {
            copy.checked.insert(item.id)
            copy.unchecked.remove(item.id)
        }
        return copy
    }

    func deselecting(_ item: RelatedItem) -> RelatedSelection {
        var copy = self
        copy.checked.remove(item.id)
        copy.unchecked.insert(item.id)
        copy.partialApprovals.remove(item.id)
        return copy
    }

    func selectingAll() -> RelatedSelection {
        var copy = self
        for item in items where item.canRemove && !item.requiresExplicitSelection {
            copy.checked.insert(item.id)
            copy.unchecked.remove(item.id)
        }
        return copy
    }

    func selectingNone() -> RelatedSelection {
        var copy = self
        copy.partialApprovals.removeAll()
        for item in items {
            copy.checked.remove(item.id)
            copy.unchecked.insert(item.id)
        }
        return copy
    }
}

enum AppFilter: String, CaseIterable, Sendable, Identifiable {
    case all
    case removable
    case relatedFiles
    case running
    case protectedApps
    case hideRecentlyUsed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All Apps"
        case .removable: "Removable"
        case .relatedFiles: "Has Related Files"
        case .running: "Running"
        case .protectedApps: "Protected"
        case .hideRecentlyUsed: "Hide Used in Last 6 Months"
        }
    }
}

/// What the last removal actually did, so the app can close the loop.
struct RemovalReceipt: Identifiable {
    let id = UUID()
    let appName: String
    /// The app's icon, captured before the move: the bundle is gone afterwards.
    let icon: NSImage
    /// Where the app bundle landed in the Trash, if the move reported it.
    let trashURL: URL?
    let relatedCount: Int
    let problems: [String]
    var appsMoved = 1

    var itemCount: Int { relatedCount + appsMoved }

    var summary: String {
        switch relatedCount {
        case 0: "Moved \(appName) to the Trash."
        case 1: "Moved \(appName) and 1 related item to the Trash."
        default: "Moved \(appName) and \(relatedCount) related items to the Trash."
        }
    }
}

struct RemovalNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor @Observable
final class AppModel {
    private(set) var rows: [AppRow] = []
    private(set) var isScanning = false
    private(set) var isDiscovering = false
    private(set) var incompleteLocations: [URL] = []
    private(set) var hasCompleteDiscovery = false
    private(set) var frozenRowRanks: [String: Int]?
    var sortOrder = SortColumn.load() {
        didSet { SortColumn.save(sortOrder) }
    }
    private(set) var removingName: String?
    private(set) var quittingForRemoval: String?
    private(set) var runningPaths: Set<String> = []
    private(set) var status: String?
    private(set) var restoring = false
    private(set) var recoveryRecords = RecoveryHistory.load()
    var recoveryNotice: RemovalNotice?
    var tableSelection: Set<String> = []
    private(set) var checkedApps: Set<String> = []
    var pendingPlan: RemovalPlan?
    var pendingBatch: RemovalBatch?
    var notice: RemovalNotice?
    var receipt: RemovalReceipt?

    @ObservationIgnored private let scanner: AppScanner
    @ObservationIgnored private let executeRemoval: (RemovalPlan) async -> RemovalResult
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var scanGeneration = UUID()
    @ObservationIgnored private var movedPathsDuringScan: Set<String> = []
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var includeContainers = false
    @ObservationIgnored private var observedLaunches = UserDefaults.standard.object(forKey: "observedLaunches") as? [String: Double] ?? [:]

    init(scanner: AppScanner = .standard,
         executeRemoval: @escaping (RemovalPlan) async -> RemovalResult = AppRemoval.performInBackground) {
        self.scanner = scanner
        self.executeRemoval = executeRemoval
    }

    var completedScans: Int { rows.count { $0.footprint != nil } }

    var selectedRow: AppRow? {
        guard tableSelection.count == 1, let id = tableSelection.first else { return nil }
        return rows.first { $0.id == id }
    }

    var canReviewRemoval: Bool {
        !isDiscovering && removingName == nil && !restoring && pendingPlan == nil && pendingBatch == nil
    }

    /// The table reports only rows it shows. An app that a filter hides stays
    /// selected until the filter is cleared, or until a click without ⌘ or ⇧
    /// (`extending`) starts a new selection, as in the Finder.
    func updateTableSelection(_ ids: Set<String>, visible: Set<String>, extending: Bool) {
        let hidden = tableSelection.subtracting(visible)
        // What the table reports when a filter took rows away. Nobody clicked.
        let isNarrowed = ids == tableSelection.intersection(visible)
        tableSelection = extending || isNarrowed ? ids.union(hidden) : ids
    }

    func setChecked(_ checked: Bool, for row: AppRow) {
        if checked {
            guard !row.app.isProtected else { return }
            checkedApps.insert(row.id)
        } else {
            checkedApps.remove(row.id)
        }
    }

    func clearCheckedApps() {
        checkedApps.removeAll()
    }

    static func row(_ row: AppRow, matches filter: AppFilter, isRunning: Bool,
                    now: Date = .now, calendar: Calendar = .current) -> Bool {
        switch filter {
        case .all:
            return true
        case .removable:
            return !row.app.isProtected
        case .relatedFiles:
            return !row.app.isProtected && row.footprint?.relatedItems.isEmpty == false
        case .running:
            return isRunning
        case .protectedApps:
            return row.app.isProtected
        case .hideRecentlyUsed:
            guard !isRunning else { return false }
            guard let lastOpened = row.lastOpened,
                  let cutoff = calendar.date(byAdding: .month, value: -6, to: now) else { return true }
            return lastOpened < cutoff
        }
    }

    var orderedRows: [AppRow] {
        let ranks = frozenRowRanks
        return rows.sorted { left, right in
            if let ranks {
                let leftRank = ranks[left.id] ?? Int.max
                let rightRank = ranks[right.id] ?? Int.max
                if leftRank != rightRank { return leftRank < rightRank }
            } else {
                for comparator in sortOrder {
                    if comparator.keyPath == \AppRow.lastOpenedSortValue,
                       (left.lastOpened == nil) != (right.lastOpened == nil) {
                        return left.lastOpened != nil
                    }
                    if comparator.keyPath == \AppRow.totalSortValue,
                       (left.footprint == nil) != (right.footprint == nil) {
                        return left.footprint != nil
                    }
                    let order = comparator.compare(left, right)
                    if order != .orderedSame { return order == .orderedAscending }
                }
            }
            let nameOrder = left.name.localizedStandardCompare(right.name)
            return nameOrder == .orderedSame ? left.id < right.id : nameOrder == .orderedAscending
        }
    }

    func start() {
        guard !didStart else { return }
        didStart = true
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        refresh()
    }

    func refresh(includingContainers: Bool? = nil, preservingStatus: Bool = false) {
        guard removingName == nil, !restoring, pendingPlan == nil, pendingBatch == nil else { return }
        if let includingContainers { includeContainers = includingContainers }
        scanTask?.cancel()
        let generation = UUID()
        scanGeneration = generation
        frozenRowRanks = Dictionary(uniqueKeysWithValues: orderedRows.enumerated().map { ($0.element.id, $0.offset) })
        movedPathsDuringScan.removeAll()
        isScanning = true
        isDiscovering = true
        if !preservingStatus { status = nil }
        refreshRunningApps()
        let scanner = scanner
        let includeContainers = includeContainers
        IconCache.clear()

        scanTask = Task {
            defer {
                if scanGeneration == generation {
                    isScanning = false
                    isDiscovering = false
                    frozenRowRanks = nil
                }
            }
            let discovery = await ScanCoordinator.discover(scanner)
            guard !Task.isCancelled, scanGeneration == generation else { return }
            let apps = discovery.apps
            incompleteLocations = discovery.incompleteLocations
            hasCompleteDiscovery = incompleteLocations.isEmpty

            let counts = apps.reduce(into: [String: Int]()) { counts, app in
                if let identifier = app.bundleIdentifier {
                    counts[identifier.lowercased(), default: 0] += 1
                }
            }
            let checkedIdentities = Dictionary(uniqueKeysWithValues: rows.filter { checkedApps.contains($0.id) }
                .map { ($0.id, $0.app.identity) })
            let discoveredRows = apps.map { app in
                let copies = counts[app.bundleIdentifier?.lowercased() ?? "", default: 0]
                return AppRow(app: app, observedLaunch: observedLaunch(for: app), hasOtherInstallations: copies > 1)
            }
            rows = discoveredRows
            isDiscovering = false
            refreshRunningApps()
            if hasCompleteDiscovery { pruneObservedLaunches() }
            let rowIDs = Set(rows.map(\.id))
            tableSelection.formIntersection(rowIDs)
            checkedApps = Set(rows.filter { checkedIdentities[$0.id] == $0.app.identity }.map(\.id))

            let selectedID = tableSelection.count == 1 ? tableSelection.first : nil
            let order = ScanCoordinator.measurementOrder(count: apps.count,
                                                        preferring: apps.firstIndex { $0.id == selectedID })
            await ScanCoordinator.measure(scanner, apps: apps, order: order, includingContainers: includeContainers) {
                updates in
                guard scanGeneration == generation else { return }
                for (index, footprint) in updates {
                    // Removal can shrink the table while this scan is measuring.
                    discoveredRows[index].footprint = footprint.updatingAfterMove(movedPathsDuringScan) ?? footprint
                }
            }
        }
    }

    private func pruneObservedLaunches() {
        let installed = Set(rows.map(\.id)).union(runningPaths)
        let pruned = observedLaunches.filter { installed.contains($0.key) }
        guard pruned.count != observedLaunches.count else { return }
        observedLaunches = pruned
        UserDefaults.standard.set(pruned, forKey: "observedLaunches")
    }

    func refreshRunningApps() {
        let installedPaths = Set(rows.map(\.id))
        var paths: Set<String> = []
        var didChange = false
        for running in NSWorkspace.shared.runningApplications {
            guard let path = running.bundleURL?.resolvingSymlinksInPath().path else { continue }
            paths.insert(path)
            if installedPaths.contains(path), let date = running.launchDate?.timeIntervalSince1970,
               date > observedLaunches[path, default: 0] {
                observedLaunches[path] = date
                didChange = true
            }
        }
        runningPaths = paths
        guard didChange else { return }

        UserDefaults.standard.set(observedLaunches, forKey: "observedLaunches")
        for row in rows {
            let date = observedLaunch(for: row.app)
            if row.observedLaunch != date {
                row.observedLaunch = date
            }
        }
    }

    func isRunning(_ app: InstalledApp) -> Bool {
        runningPaths.contains(app.id)
    }

    private func observedLaunch(for app: InstalledApp) -> Date? {
        guard let timestamp = observedLaunches[app.id],
              timestamp >= Double(app.identity.createdSeconds)
        else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    func prepareRemoval(for row: AppRow, relatedIDs: Set<String>) {
        guard canReviewRemoval,
              let plan = makePlan(for: row, relatedIDs: relatedIDs) else { return }
        receipt = nil
        pendingPlan = plan
    }

    func prepareSelectedRemoval(relatedIDs: (AppRow) -> Set<String>) {
        guard canReviewRemoval else { return }
        let ids = checkedApps.isEmpty ? tableSelection : checkedApps
        let selected = orderedRows.filter { ids.contains($0.id) }
        guard !selected.isEmpty, selected.count == ids.count else { return }
        var plans: [RemovalPlan] = []
        var blocked: [String] = []
        for row in selected {
            if let plan = makePlan(for: row, relatedIDs: relatedIDs(row)) {
                plans.append(plan)
            } else {
                blocked.append(row.app.name)
            }
        }
        guard blocked.isEmpty else {
            notice = RemovalNotice(title: "Some selected apps can’t be moved",
                                   message: blocked.joined(separator: "\n")
                                       + "\n\nDeselect these apps to continue.")
            return
        }
        if plans.count == 1 {
            receipt = nil
            pendingPlan = plans.first
            return
        }
        let batch = RemovalBatch(plans: plans)
        guard !batch.hasOverlappingPaths else {
            notice = RemovalNotice(title: "Some selected paths overlap",
                                   message: "Review overlapping items separately before moving them.")
            return
        }
        receipt = nil
        pendingBatch = batch
    }

    private func makePlan(for row: AppRow, relatedIDs: Set<String>) -> RemovalPlan? {
        guard let current = rows.first(where: { $0.id == row.id && $0.app.identity == row.app.identity }),
              !current.app.isProtected
        else { return nil }

        let related = current.hasOtherInstallations || !hasCompleteDiscovery ? [] : (current.footprint?.relatedItems ?? []).filter {
            relatedIDs.contains($0.id) && $0.canRemove
        }
        return RemovalPlan(app: current.app, relatedItems: related, bundleUsage: current.footprint?.bundle)
    }

    func confirmRemoval(_ plan: RemovalPlan) {
        guard pendingPlan?.id == plan.id, removingName == nil else { return }
        pendingPlan = nil
        startRemoval([plan])
    }

    func confirmBatch(_ batch: RemovalBatch) {
        guard pendingBatch?.id == batch.id, removingName == nil else { return }
        pendingBatch = nil
        startRemoval(batch.plans)
    }

    private func isInUse(_ plan: RemovalPlan) -> Bool {
        NSWorkspace.shared.runningApplications.contains { active in
            guard !active.isTerminated else { return false }
            let app = plan.app
            if belongsToApp(active, app: app) { return true }
            guard let identifier = app.bundleIdentifier else { return false }
            return active.bundleIdentifier?.caseInsensitiveCompare(identifier) == .orderedSame
                && (active.bundleURL == nil || !plan.relatedItems.isEmpty)
        }
    }

    private func startRemoval(_ plans: [RemovalPlan]) {
        guard let first = plans.first else { return }
        if plans.contains(where: { !$0.relatedItems.isEmpty }), !hasCompleteDiscovery {
            notice = RemovalNotice(title: "App discovery is incomplete",
                                   message: "Scan all app locations again before removing related files.")
            return
        }
        let icons = Dictionary(uniqueKeysWithValues: plans.map { ($0.app.id, IconCache.icon(for: $0.app.url)) })
        removingName = plans.count == 1 ? first.app.name : "\(plans.count) apps"
        status = nil

        Task {
            let batchResult = await AppRemoval.runBatch(plans, isInUse: isInUse,
                                                        prepare: quitForRemoval, execute: executeRemoval)
            let results = batchResult.attempted
            let records = results.flatMap { $0.1.trashed.compactMap(\.recovery) }
            if !records.isEmpty {
                recoveryRecords = Array((records.reversed() + recoveryRecords).prefix(100))
                RecoveryHistory.save(recoveryRecords)
            }
            let stopped = batchResult.wasCancelled
            var problems = batchResult.problems
            let moved = results.filter { $0.1.moved.contains($0.0.app.url) }
            applyMovedItems(apps: moved.map { $0.0.app }, paths: Set(results.flatMap { $0.1.moved.map(\.path) }))
            removingName = nil
            if let (firstMoved, firstResult) = moved.first, let icon = icons[firstMoved.app.id] {
                if stopped { problems.append("Removal was canceled after some items moved.") }
                let remaining = plans.count - moved.count
                if remaining > 0 {
                    problems.append(remaining == 1 ? "One selected app was left in place." : "\(remaining) selected apps were left in place.")
                }
                let appName = moved.count == 1 ? firstMoved.app.name : "\(moved.count) apps"
                let relatedCount = moved.reduce(0) { $0 + $1.1.moved.count - 1 }
                receipt = RemovalReceipt(appName: appName, icon: icon,
                                         trashURL: firstResult.trashed.first { $0.original == firstMoved.app.url }?.trash,
                                         relatedCount: relatedCount, problems: problems, appsMoved: moved.count)
            } else if !problems.isEmpty {
                notice = RemovalNotice(title: "Couldn’t move the selected apps to Trash",
                                       message: problems.joined(separator: "\n\n"))
            } else if stopped {
                status = "Removal canceled."
            }
        }
    }

    func putBack(_ selected: Set<UUID>) {
        guard !restoring, removingName == nil, pendingPlan == nil, pendingBatch == nil else { return }
        let records = recoveryRecords.filter { selected.contains($0.id) }
        guard !records.isEmpty else { return }
        restoring = true
        scanGeneration = UUID()
        scanTask?.cancel()
        isScanning = false
        isDiscovering = false
        frozenRowRanks = nil

        Task {
            let (restored, failures) = await Task.detached {
                var restored: Set<UUID> = []
                var failures: [String] = []
                for record in records {
                    do {
                        try TrashRecovery.putBack(record)
                        restored.insert(record.id)
                    } catch {
                        failures.append("\(record.original.path)\n\(error.localizedDescription)")
                    }
                }
                return (restored, failures)
            }.value

            restoring = false
            if !restored.isEmpty {
                recoveryRecords.removeAll { restored.contains($0.id) }
                RecoveryHistory.save(recoveryRecords)
                receipt = nil
            }
            let count = restored.count
            let title = count == 1 ? "Put 1 item back" : "Put \(count) items back"
            if failures.isEmpty {
                status = title
            } else {
                recoveryNotice = RemovalNotice(title: count == 0 ? "Couldn’t put the selected items back" : title,
                                               message: failures.joined(separator: "\n\n"))
            }
            refresh(preservingStatus: true)
        }
    }

    private func applyMovedItems(apps: [InstalledApp], paths: Set<String>) {
        guard !paths.isEmpty else { return }
        for app in apps {
            Self.removeRow(app, from: &rows)
            tableSelection.remove(app.id)
            checkedApps.remove(app.id)
        }
        if isScanning { movedPathsDuringScan.formUnion(paths) }
        for row in rows {
            if let footprint = row.footprint, let updated = footprint.updatingAfterMove(paths) {
                row.footprint = updated
            }
        }
        refreshRunningApps()
        if hasCompleteDiscovery { pruneObservedLaunches() }
    }

    static func removeRow(_ app: InstalledApp, from rows: inout [AppRow]) {
        rows.removeAll { $0.id == app.id }
        guard let identifier = app.bundleIdentifier?.lowercased() else { return }
        let remaining = rows.filter { $0.app.bundleIdentifier?.lowercased() == identifier }
        for row in remaining { row.hasOtherInstallations = remaining.count > 1 }
    }

    func open(_ app: InstalledApp) {
        guard removingName == nil else { return }
        if !NSWorkspace.shared.open(app.url) {
            notice = RemovalNotice(title: "Couldn’t open \(app.name)", message: app.url.path)
        }
    }

    func copyPath(_ app: InstalledApp) {
        guard removingName == nil else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(app.url.path, forType: .string)
    }

    func quit(_ app: InstalledApp) {
        guard removingName == nil, !app.isProtected else { return }
        Task {
            if !(await requestQuit(app)) {
                notice = RemovalNotice(title: "Couldn’t quit \(app.name)",
                                       message: "\(app.name) is still running. Quit it manually, then try again.")
            }
        }
    }

    private func quitForRemoval(_ plan: RemovalPlan) async -> String? {
        guard !runningCopies(of: plan.app).isEmpty else { return nil }
        quittingForRemoval = plan.app.name
        defer { quittingForRemoval = nil }
        if await requestQuit(plan.app) { return nil }
        return "Couldn’t quit \(plan.app.name). Respond to any save prompts in the app, then try again."
    }

    private func belongsToApp(_ running: NSRunningApplication, app: InstalledApp) -> Bool {
        guard let path = running.bundleURL?.resolvingSymlinksInPath().path else { return false }
        return path == app.id || path.hasPrefix(app.id + "/")
    }

    private func runningCopies(of app: InstalledApp) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && belongsToApp($0, app: app) }
    }

    private func requestQuit(_ app: InstalledApp) async -> Bool {
        guard !app.isProtected else { return false }
        let deadline = ContinuousClock.now + .seconds(15)
        let running = runningCopies(of: app)
        running.forEach { $0.terminate() }
        defer { refreshRunningApps() }
        while !runningCopies(of: app).isEmpty {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return false }
        }
        return true
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Opens the user's Trash so they can see what was moved and restore it.
    func openTrash() {
        guard let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: false)
        else {
            notice = RemovalNotice(title: "Couldn’t open the Trash",
                                   message: "Open the Trash in the Dock instead.")
            return
        }
        if !NSWorkspace.shared.open(trash) {
            notice = RemovalNotice(title: "Couldn’t open the Trash", message: trash.path)
        }
    }

    func openVendorUninstaller(for row: AppRow) {
        guard let url = row.app.vendorUninstaller else { return }
        if !NSWorkspace.shared.open(url) {
            notice = RemovalNotice(title: "Couldn’t open the uninstaller", message: url.path)
        }
    }
}

enum ScanCoordinator {
    static func discover(_ scanner: AppScanner) async -> AppDiscovery {
        let work = Task.detached(priority: .userInitiated) { await scanner.discoverConcurrently() }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    static func measurementOrder(count: Int, preferring index: Int?) -> [Int] {
        guard let index, (0..<count).contains(index) else { return Array(0..<count) }
        return [index] + (0..<count).filter { $0 != index }
    }

    static func measure(
        _ scanner: AppScanner,
        apps: [InstalledApp],
        order: [Int],
        includingContainers: Bool,
        publish: @MainActor @Sendable ([(Int, AppFootprint)]) -> Void
    ) async {
        await withTaskGroup(of: (Int, AppFootprint).self) { group in
            var remaining = order.makeIterator()
            func enqueueNext() {
                guard let index = remaining.next() else { return }
                let app = apps[index]
                group.addTask { (index, scanner.measure(app, includingContainers: includingContainers)) }
            }
            for _ in 0..<min(3, order.count) { enqueueNext() }

            var pending: [(Int, AppFootprint)] = []
            var lastFlush = ContinuousClock.now
            for await result in group {
                guard !Task.isCancelled else { return }
                enqueueNext()
                pending.append(result)
                if result.0 == order.first || pending.count >= 8 || ContinuousClock.now - lastFlush >= .milliseconds(50) {
                    await publish(pending)
                    pending.removeAll(keepingCapacity: true)
                    lastFlush = ContinuousClock.now
                }
            }
            if !pending.isEmpty, !Task.isCancelled { await publish(pending) }
        }
    }
}


private enum RecoveryHistory {
    static let key = "uninstall.verifiedTrashHistory"

    static func load() -> [TrashRecoveryRecord] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([TrashRecoveryRecord].self, from: data)
        else { return [] }
        return Array(records.prefix(100))
    }

    static func save(_ records: [TrashRecoveryRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
