import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func diskSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func diskSize(_ usage: DiskUsage) -> String {
    if usage.isComplete { return usage.bytes == 0 ? "None" : diskSize(usage.bytes) }
    return usage.bytes > 0 ? "≥ " + diskSize(usage.bytes) : "Unavailable"
}

func displayedPath(_ url: URL, homePath: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
    url.path.hasPrefix(homePath + "/") ? "~" + url.path.dropFirst(homePath.count) : url.path
}

func csvTextField(_ value: String) -> String {
    let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
    let safe = first.map { "=+-@".contains($0) } == true ? "'" + value : value
    return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

struct ContentView: View {
    @State private var model = AppModel()
    @State private var search = ""
    // Explicit per-item decisions, kept across rescans. An item that has never been
    // decided falls back to its category default, so related files discovered by a
    // later scan are selected the same way as the ones found the first time.
    @State private var checkedByApp: [String: Set<String>] = [:]
    @State private var uncheckedByApp: [String: Set<String>] = [:]
    @State private var partialApprovalsByApp: [String: Set<String>] = [:]
    @State private var showingHistory = false

    @FocusState private var searchFocused: Bool
    @State private var filter: AppFilter = .all

    private var visibleRows: [AppRow] {
        let now = Date.now
        let calendar = Calendar.current
        return model.orderedRows.filter {
            appMatchesSearchTerm($0.app, search)
                && AppModel.row($0, matches: filter, isRunning: model.isRunning($0.app), now: now, calendar: calendar)
        }
    }

    private var tableSortOrder: Binding<[KeyPathComparator<AppRow>]> {
        Binding(get: { model.frozenRowRanks == nil ? model.sortOrder : [] }, set: { model.sortOrder = $0 })
    }

    var body: some View {
        @Bindable var model = model

        HSplitView {
            VStack(spacing: 0) {
                searchField
                Divider()
                appList
                Divider()
                statusBar
            }
            .frame(minWidth: 440, idealWidth: 550)

            VStack(spacing: 0) {
                if let receipt = model.receipt {
                    receiptCard(for: receipt)
                    Divider()
                }
                if !model.checkedApps.isEmpty || model.tableSelection.count > 1 {
                    removalSelectionControls
                    Divider()
                }
                if let row = model.selectedRow {
                    details(for: row)
                } else {
                    if model.tableSelection.count <= 1 {
                        ContentUnavailableView("Select an App", systemImage: "macwindow",
                                               description: Text("Review its storage and choose what to remove."))
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(minWidth: 320, idealWidth: 380, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 770, minHeight: 470)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button("Scan Again") { scan(includingContainers: false) }
                    Button("Scan Including App Containers") { scan(includingContainers: true) }
                } label: {
                    Label("Scan Apps", systemImage: "arrow.clockwise")
                }
                .help("Scan installed apps and related files")
                .disabled(model.removingName != nil)
            }

            ToolbarItem(placement: .automatic) {
                Menu {
                    sortItem("Largest First", order: [KeyPathComparator(\AppRow.totalSortValue, order: .reverse)])
                    sortItem("Smallest First", order: [KeyPathComparator(\AppRow.totalSortValue)])
                    sortItem("Recently Opened", order: [KeyPathComparator(\AppRow.lastOpenedSortValue, order: .reverse)])
                    sortItem("Least Recently Opened", order: [KeyPathComparator(\AppRow.lastOpenedSortValue)])
                    sortItem("Name", order: [KeyPathComparator(\AppRow.name)])
                } label: {
                    Label("Sort Apps", systemImage: "arrow.up.arrow.down")
                }
            }

            ToolbarItem(placement: .automatic) {
                Picker(selection: $filter) {
                    ForEach(AppFilter.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Filter Apps", systemImage: "line.3.horizontal.decrease.circle")
                }
                .pickerStyle(.menu)
            }
        }
        .task { model.start() }
        .onChange(of: model.hasCompleteDiscovery) { _, complete in
            if !complete { partialApprovalsByApp.removeAll() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .receive(on: RunLoop.main)) { _ in
            model.refreshRunningApps()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: RunLoop.main)) { _ in
            model.refreshRunningApps()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshRunningApps()
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallFocusSearch)) { _ in
            searchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallScanAgain)) { _ in
            scan(includingContainers: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallScanIncludingContainers)) { _ in
            scan(includingContainers: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallShowHistory)) { _ in
            if model.pendingPlan == nil, model.pendingBatch == nil, model.removingName == nil {
                showingHistory = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallExportList)) { _ in
            exportCurrentList()
        }
        .onExitCommand {
            // Escape clears an active search before it does anything else.
            if !search.isEmpty {
                search = ""
            } else {
                searchFocused = false
            }
        }
        .sheet(item: $model.pendingPlan) { plan in
            RemovalReview(plan: plan, willQuitRunningApps: model.isRunning(plan.app),
                          cancel: { model.pendingPlan = nil },
                          confirm: { model.confirmRemoval(plan) })
        }
        .sheet(item: $model.pendingBatch) { batch in
            BatchRemovalReview(batch: batch,
                               willQuitRunningApps: batch.plans.contains { model.isRunning($0.app) },
                               cancel: { model.pendingBatch = nil },
                               confirm: { model.confirmBatch(batch) })
        }
        .sheet(isPresented: $showingHistory) {
            TrashHistoryView(model: model)
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("OK")))
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search apps", text: $search)
                .focused($searchFocused)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search apps")
                .accessibilityValue(search.isEmpty ? "Empty" : search)
            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func sortItem(_ title: String, order: [KeyPathComparator<AppRow>]) -> some View {
        Button {
            model.sortOrder = order
        } label: {
            if model.sortOrder == order {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private var appList: some View {
        let rows = visibleRows

        let selection = Binding(
            get: { model.tableSelection },
            set: { ids in
                let hidden = model.tableSelection.subtracting(rows.map(\.id))
                model.tableSelection = ids.union(hidden)
            }
        )
        return Table(rows, selection: selection, sortOrder: tableSortOrder) {
            TableColumn("App", value: \.name) { row in
                HStack(spacing: 8) {
                    appCheckbox(for: row)
                    AppIcon(url: row.app.url, size: 24)
                    Text(row.name).lineLimit(1)
                    if model.isRunning(row.app) {
                        Image(systemName: "circle.fill").imageScale(.small)
                            .foregroundStyle(.green)
                            .accessibilityLabel("\(row.name) is running")
                    }
                }
                .padding(.vertical, 2)
            }
            .width(min: 160, ideal: 245)

            TableColumn("Total Size", value: \.totalSortValue) { row in
                Group {
                    if let footprint = row.footprint {
                        Text(diskSize(DiskUsage(bytes: footprint.totalBytes, isComplete: footprint.isComplete)))
                    } else {
                        Text("—")
                    }
                }
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            .width(min: 92, ideal: 104, max: 130)

            TableColumn("Last Opened", value: \.lastOpenedSortValue) { row in
                if let date = row.lastOpened {
                    Text(lastOpenedLabel(date))
                        .help(date.formatted(date: .complete, time: .shortened))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Unknown").foregroundStyle(.tertiary)
                }
            }
            .width(min: 100, ideal: 112, max: 140)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.count == 1, let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                rowActions(for: row)
            }
        }
        .overlay {
            if rows.isEmpty {
                if model.isDiscovering && model.rows.isEmpty {
                    ProgressView("Finding installed apps…")
                } else if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: search)
                } else if filter != .all, !model.rows.isEmpty {
                    ContentUnavailableView("No Apps Match This Filter", systemImage: "line.3.horizontal.decrease.circle")
                } else if !model.incompleteLocations.isEmpty {
                    ContentUnavailableView("Scan Incomplete", systemImage: "exclamationmark.triangle",
                                           description: Text("Some app locations couldn’t be scanned."))
                } else {
                    ContentUnavailableView("No Apps Found", systemImage: "macwindow")
                }
            }
        }
    }

    private func appCheckbox(for row: AppRow) -> some View {
        Toggle("Include \(row.name) in batch removal", isOn: Binding(
            get: { model.checkedApps.contains(row.id) },
            set: { model.setChecked($0, for: row) }
        ))
        .toggleStyle(.checkbox)
        .labelsHidden()
        .disabled(row.app.isProtected || model.removingName != nil)
    }

    @ViewBuilder
    private func rowActions(for row: AppRow) -> some View {
        Group {
            Button("Open") { model.open(row.app) }
            Button("Reveal in Finder") { model.reveal(row.app.url) }
            Button("Copy Path") { model.copyPath(row.app) }
            if model.isRunning(row.app), !row.app.isProtected {
                Button("Quit") { model.quit(row.app) }
            }
        }
        .disabled(model.removingName != nil)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let quitting = model.quittingForRemoval {
                ProgressView().controlSize(.small)
                Text("Quitting \(quitting)…")
            } else if let removing = model.removingName {
                ProgressView().controlSize(.small)
                Text("Moving \(removing) to Trash…")
            } else if model.isDiscovering {
                Text("Finding apps…")
            } else if model.isScanning && !model.rows.isEmpty {
                let completed = model.completedScans
                ProgressView(value: Double(completed), total: Double(model.rows.count))
                    .frame(width: 64)
                Text("Measuring \(completed) of \(model.rows.count) apps…")
            } else if let status = model.status {
                Image(systemName: "checkmark.circle")
                    .accessibilityHidden(true)
                Text(status)
            } else if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all {
                Text("\(visibleRows.count) of \(model.rows.count) match")
            } else {
                Text("\(visibleRows.count) \(visibleRows.count == 1 ? "app" : "apps")")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 31)
        .accessibilityIdentifier("scanStatus")
    }

    private var removalSelectionControls: some View {
        let checked = model.checkedApps.count
        let count = checked > 0 ? checked : model.tableSelection.count
        return HStack(spacing: 10) {
            Text(count == 1 ? "1 app selected" : "\(count) apps selected")
                .font(.callout.weight(.medium))
            Spacer(minLength: 0)
            if checked > 0 {
                Button("Clear") { model.clearCheckedApps() }
                    .accessibilityLabel("Clear app checkboxes")
                    .disabled(model.removingName != nil)
            }
            Button(count == 1 ? "Review App…" : "Review Batch…") {
                model.prepareSelectedRemoval(relatedIDs: checkedFiles)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canReviewRemoval)
        }
        .padding(14)
    }

    private func details(for row: AppRow) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    identityHeader(for: row)
                    AppResearchPanel(app: row.app)
                        .id(ObjectIdentifier(row))
                    if let footprint = row.footprint {
                        storageCard(for: footprint)
                        relatedFiles(for: row, footprint: footprint)
                    } else {
                        ProgressView("Measuring storage…").controlSize(.small)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            controls(for: row)
                .padding(14)
        }
    }

    /// What the last removal did, with a way to look at the result. Partial
    /// failures come first and read as a warning, not a celebration.
    private func receiptCard(for receipt: RemovalReceipt) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(nsImage: receipt.icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                if !receipt.problems.isEmpty {
                    // Failures first: a card that opens with a green tick and buries
                    // the problem under it reads as a success.
                    Label("Some selected items couldn’t be moved", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    ForEach(receipt.problems, id: \.self) { problem in
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                    Text(receipt.summary).font(.caption)
                } else {
                    Label(receipt.summary, systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                }
                Text("Files go to the Trash, where you can restore them. "
                    + "Empty the Trash to reclaim the space.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Open Trash") { model.openTrash() }
                        .controlSize(.small)
                    if !model.recoveryRecords.isEmpty {
                        Button("Put Back…") { showingHistory = true }
                            .controlSize(.small)
                    }
                    Button("Reveal in Finder") {
                        if let trashURL = receipt.trashURL {
                            model.reveal(trashURL)
                        } else {
                            model.openTrash()
                        }
                    }
                    .controlSize(.small)
                    .help(receipt.trashURL == nil
                          ? "The Trash destination was not reported; opening the Trash instead."
                          : "Show the app in the Trash")
                    Spacer(minLength: 0)
                    Button("Dismiss") { model.receipt = nil }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                }
                .padding(.top, 3)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(receipt.problems.isEmpty ? Color.accentColor.opacity(0.08) : Color.orange.opacity(0.1))
    }

    // MARK: Identity header

    private func identityHeader(for row: AppRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                AppIcon(url: row.app.url, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.name)
                        .font(.title2.weight(.semibold))
                        .textSelection(.enabled)
                    if let version = row.app.version {
                        Text("Version \(version)").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(displayedPath(row.app.url))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            let chips = statusChips(for: row)
            if !chips.isEmpty {
                HStack(spacing: 6) {
                    ForEach(chips) { chip in
                        StatusChip(chip: chip)
                    }
                }
            }
        }
    }

    private func statusChips(for row: AppRow) -> [AppStatusChip] {
        var chips: [AppStatusChip] = []
        if row.app.isProtected {
            chips.append(AppStatusChip(title: "Protected", systemImage: "lock",
                                       explanation: "Uninstall shows this app’s size but will not move it."))
        }
        if model.isRunning(row.app) {
            chips.append(AppStatusChip(title: "Running", systemImage: "play",
                                       explanation: "Uninstall will ask this app to quit when you confirm removal."))
        }
        if row.hasOtherInstallations {
            chips.append(AppStatusChip(title: "Duplicate install", systemImage: "rectangle.2.onrectangle",
                                       explanation: "Another installed copy uses the same bundle ID, so related files are shared and cannot be removed."))
        }
        if row.app.vendorUninstaller != nil {
            chips.append(AppStatusChip(title: "Vendor uninstaller", systemImage: "wrench.and.screwdriver",
                                       explanation: "The vendor ships an uninstaller for this app. Click to open it.",
                                       action: { model.openVendorUninstaller(for: row) }))
        }
        return chips
    }

    // MARK: Storage

    private func storageCard(for footprint: AppFootprint) -> some View {
        let total = footprint.totalBytes
        let slices = storageSlices(for: footprint)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                Text("Storage").font(.headline)
                Spacer()
                Text(diskSize(DiskUsage(bytes: total, isComplete: footprint.isComplete)))
                    .font(.headline).monospacedDigit()
            }

            if total > 0 {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        ForEach(slices.filter { $0.usage.bytes > 0 }) { slice in
                            slice.color
                                .frame(width: geometry.size.width * CGFloat(slice.usage.bytes) / CGFloat(total))
                        }
                    }
                }
                .frame(height: 8)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .accessibilityElement()
                .accessibilityLabel("Measured storage breakdown")
                .accessibilityValue(slices.map { "\($0.name) \(diskSize($0.usage))" }.joined(separator: ", "))

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(slices) { slice in
                        legend(slice.color, slice.name, diskSize(slice.usage))
                    }
                }
            }

            Text("Allocated space for the app bundle and the related files Uninstall can identify. "
                + "Space stays in use until the Trash is emptied. Shared storage and snapshots can affect how much becomes available.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !footprint.isComplete {
                if footprint.relatedItems.contains(where: \.needsContainerScan) {
                    Label("App container not yet scanned.", systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !footprint.bundle.isComplete || !footprint.relatedInventoryComplete
                || footprint.relatedItems.contains(where: { !$0.needsContainerScan && !$0.usage.isComplete }) {
                Label("Some sizes are unavailable, so the measured total may be lower.",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private struct StorageSlice: Identifiable {
        var id: String { name }
        let name: String
        let usage: DiskUsage
        let color: Color
    }

    private func storageSlices(for footprint: AppFootprint) -> [StorageSlice] {
        let colors: [Color] = [.teal, .indigo, .orange, .purple, .mint, .pink, .cyan]
        let related = Dictionary(grouping: footprint.relatedItems, by: \.category)
        let app = StorageSlice(name: "App", usage: footprint.bundle, color: .accentColor)
        return [app] + RelatedCategory.allCases.enumerated().compactMap { index, category in
            guard let items = related[category], items.contains(where: { !$0.needsContainerScan }) else { return nil }
            let usage = DiskUsage(bytes: items.reduce(0) { $0 + $1.usage.bytes },
                                  isComplete: items.allSatisfy(\.usage.isComplete))
            return StorageSlice(name: category.rawValue, usage: usage, color: colors[index % colors.count])
        }
    }

    private func legend(_ color: Color, _ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(label).foregroundStyle(.secondary)
            if !value.isEmpty {
                Text(value).monospacedDigit()
            }
        }
        .font(.caption)
    }

    // MARK: Related files

    private func relatedFiles(for row: AppRow, footprint: AppFootprint) -> some View {
        let items = footprint.relatedItems
        let selectable = items.filter(\.canRemove)
        let selectionDisabled = !model.hasCompleteDiscovery || row.hasOtherInstallations
            || row.app.isProtected || model.removingName != nil

        return VStack(alignment: .leading, spacing: 10) {
            Divider()

            HStack(alignment: .firstTextBaseline) {
                Text("Related Files").font(.headline)
                Spacer()
                if !selectable.isEmpty && !selectionDisabled {
                    Button("All") { selectAll(items, in: row) }
                        .buttonStyle(.borderless)
                    Button("Defaults") {
                        checkedByApp[row.id] = nil
                        uncheckedByApp[row.id] = nil
                        partialApprovalsByApp[row.id] = nil
                    }
                    .buttonStyle(.borderless)
                    Button("None") { selectNone(items, in: row) }
                        .buttonStyle(.borderless)
                }
            }
            .font(.caption)

            if !model.incompleteLocations.isEmpty {
                Text("Some app locations couldn’t be scanned. Related files may be shared with another copy.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.incompleteLocations, id: \.self) { url in
                    Text(displayedPath(url)).font(.caption).textSelection(.enabled)
                }
            } else if !model.hasCompleteDiscovery {
                Text("Related-file choices become available after app discovery.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if row.hasOtherInstallations {
                Text("Another installed copy uses the same bundle ID, so its related files are shared. "
                    + "They are never selected.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if row.app.isProtected {
                Text("Storage covers the app bundle only.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if items.isEmpty {
                Text("No related files found.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Caches and logs are selected by default; preferences, saved data and "
                    + "containers are not.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(fileGroups, id: \.title) { group in
                let members = items.filter { group.categories.contains($0.category) }
                if !members.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.title).font(.caption.weight(.semibold))
                        Text(group.note).font(.caption).foregroundStyle(.secondary)
                        ForEach(members) { item in
                            relatedFileRow(item, row: row, selectionDisabled: selectionDisabled)
                        }
                    }
                }
            }
        }
    }

    private var fileGroups: [(title: String, note: String, categories: [RelatedCategory])] {
        [("Caches and Logs", "Usually regenerate as the app is used.", [.cache, .logs, .diagnostics]),
         ("Settings and Support", "May contain preferences, documents, or saved state.", [.preferences, .support, .savedState]),
         ("Website Data", "May include sign-in data.", [.webData]),
         ("Integrations", "May affect background helpers or other apps.", [.scripts, .launchAgent, .preferencePane, .plugin, .quickLook]),
         ("App Containers", "May contain documents and other app data.", [.container])]
    }

    private func relatedFileRow(_ item: RelatedItem, row: AppRow, selectionDisabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle(item.category.rawValue, isOn: binding(for: item, in: row))
                    .toggleStyle(.checkbox)
                    .disabled(!item.canRemove || selectionDisabled)
                Spacer(minLength: 4)
                Text(item.needsContainerScan ? "Scan needed" : diskSize(item.usage))
                    .monospacedDigit()
                Button {
                    model.reveal(item.url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .disabled(model.removingName != nil)
            }
            Text(displayedPath(item.url))
                .textSelection(.enabled)
            if item.needsContainerScan {
                Button("Scan Including App Containers") { scan(includingContainers: true) }
                    .disabled(model.isScanning || model.removingName != nil)
            } else if item.requiresExplicitSelection {
                Text("Some contents could not be read. Select this folder explicitly to move it and its contents.")
                    .foregroundStyle(.secondary)
            } else if let note = item.category.note {
                Text(note)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private func selectAll(_ items: [RelatedItem], in row: AppRow) {
        let updated = selection(for: row).selectingAll()
        checkedByApp[row.id] = updated.checked
        uncheckedByApp[row.id] = updated.unchecked
        partialApprovalsByApp[row.id] = updated.partialApprovals
    }

    private func selectNone(_ items: [RelatedItem], in row: AppRow) {
        let updated = selection(for: row).selectingNone()
        checkedByApp[row.id] = updated.checked
        uncheckedByApp[row.id] = updated.unchecked
        partialApprovalsByApp[row.id] = updated.partialApprovals
    }

    // MARK: Footer

    private func controls(for row: AppRow) -> some View {
        let blocked = row.app.isProtected || !model.canReviewRemoval
        let sharedData = row.hasOtherInstallations
        let selected = checkedFiles(for: row)
        let removeFiles = !selected.isEmpty && !sharedData
        let primaryTitle = removeFiles ? "Review & Remove…" : "Remove App Only…"

        return VStack(alignment: .leading, spacing: 10) {
            if let chip = statusChips(for: row).first {
                Label(chip.title, systemImage: chip.systemImage)
                    .font(.caption).foregroundStyle(.secondary)
                Text(chip.explanation)
                    .font(.caption).foregroundStyle(.secondary)
            } else if selected.isEmpty && !sharedData {
                Text("No related files selected — only the app bundle will move.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if sharedData {
                Text("Only the app bundle can move while another copy shares its data.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Selected to remove")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(selectedBytesLabel(for: row))
                        .font(.callout.weight(.medium)).monospacedDigit()
                }
                Spacer(minLength: 8)

                Button {
                    model.reveal(row.app.url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .disabled(model.removingName != nil)

                if removeFiles {
                    Button("App Only") { model.prepareRemoval(for: row, relatedIDs: []) }
                        .buttonStyle(.borderless)
                        .disabled(blocked)
                }

                Button(primaryTitle) {
                    model.prepareRemoval(for: row, relatedIDs: selected)
                }
                .buttonStyle(.borderedProminent)
                .disabled(blocked)
            }
        }
    }

    private func selectedBytesLabel(for row: AppRow) -> String {
        guard let footprint = row.footprint else { return "—" }
        let current = selection(for: row)
        let bundle = footprint.bundle.bytes
        let complete = footprint.bundle.isComplete && current.isComplete
        return diskSize(DiskUsage(bytes: bundle + current.selectedBytes, isComplete: complete))
    }

    /// The selection rules for one row, including whether the row allows related
    /// removal at all. A duplicate install or a protected app never does, so its
    /// footer total and its primary action agree with its toggles.
    private func selection(for row: AppRow) -> RelatedSelection {
        RelatedSelection(allowsRelatedRemoval: model.hasCompleteDiscovery
                            && !row.hasOtherInstallations && !row.app.isProtected,
                         items: row.footprint?.relatedItems ?? [],
                         checked: checkedByApp[row.id] ?? [],
                         unchecked: uncheckedByApp[row.id] ?? [],
                         partialApprovals: partialApprovalsByApp[row.id] ?? [])
    }

    private func checkedFiles(for row: AppRow) -> Set<String> {
        selection(for: row).selectedIDs
    }

    private func binding(for item: RelatedItem, in row: AppRow) -> Binding<Bool> {
        Binding {
            selection(for: row).selectedIDs.contains(item.id)
        } set: { checked in
            let updated = checked
                ? selection(for: row).selecting(item)
                : selection(for: row).deselecting(item)
            checkedByApp[row.id] = updated.checked
            uncheckedByApp[row.id] = updated.unchecked
            partialApprovalsByApp[row.id] = updated.partialApprovals
        }
    }

    private func exportCurrentList() {
        guard model.pendingPlan == nil, model.pendingBatch == nil, model.removingName == nil, !showingHistory else { return }
        var lines = ["Name,Bundle ID,Path,Measured Bytes,Last Opened"]
        for row in visibleRows {
            let cells = [csvTextField(row.app.name), csvTextField(row.app.bundleIdentifier ?? ""),
                         csvTextField(row.app.url.path), row.footprint.map { String($0.totalBytes) } ?? "",
                         csvTextField(row.lastOpened?.ISO8601Format() ?? "")]
            lines.append(cells.joined(separator: ","))
        }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Uninstall Apps.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try (lines.joined(separator: "\r\n") + "\r\n").write(to: destination, atomically: true, encoding: .utf8)
        } catch {
            model.notice = RemovalNotice(title: "Couldn’t export the app list", message: error.localizedDescription)
        }
    }

    private func scan(includingContainers: Bool) {
        guard model.pendingPlan == nil, model.pendingBatch == nil, model.removingName == nil, !showingHistory else { return }
        partialApprovalsByApp.removeAll()
        model.receipt = nil
        model.refresh(includingContainers: includingContainers)
    }


}

private struct AppStatusChip: Identifiable {
    let title: String
    let systemImage: String
    let explanation: String
    var action: (() -> Void)?
    var id: String { title }
}

private struct StatusChip: View {
    let chip: AppStatusChip

    var body: some View {
        if let action = chip.action {
            Button(action: action) {
                label
            }
            .buttonStyle(.plain)
        } else {
            label
        }
    }

    private var label: some View {
        Label(chip.title, systemImage: chip.systemImage)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.6), in: Capsule())
            .help(chip.explanation)
    }
}

private struct AppIcon: View {
    let url: URL
    let size: CGFloat

    var body: some View {
        Image(nsImage: IconCache.icon(for: url))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct AppResearchPanel: View {
    let app: InstalledApp

    private enum Phase {
        case ready
        case loading
        case found(AppResearch.Profile)
        case noMatch
        case failed
    }

    private enum AIPhase {
        case ready
        case loading
        case found(AIAppResearch.Summary, AIResearchProvider)
        case needsKey(String)
        case failed(String)
        case cancelled
    }

    private struct AIRequest: Equatable {
        let id = UUID()
        let provider: AIResearchProvider
    }

    @AppStorage(AIResearchProvider.preferenceKey) private var aiProvider: AIResearchProvider = .openAI
    @State private var phase: Phase = .ready
    @State private var request: UUID?
    @State private var aiPhase: AIPhase = .ready
    @State private var aiRequest: AIRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .ready = phase, case .ready = aiPhase {
                Text("Online research uses this app’s name and bundle ID when available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch phase {
            case .ready:
                if app.bundleIdentifier == nil {
                    Text("Catalog lookup needs a bundle ID.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button(action: startLookup) {
                        Label("Look Up Online", systemImage: "magnifyingglass")
                    }
                    .help("Look up this app with Apple and Homebrew")
                }
            case .loading:
                HStack {
                    ProgressView("Looking up the app…").controlSize(.small)
                    Spacer()
                    Button("Cancel") {
                        request = nil
                        phase = .ready
                    }
                }
            case .found(let profile):
                Text(verbatim: profile.title).font(.subheadline.weight(.semibold))
                if let publisher = profile.publisher {
                    Text(verbatim: publisher).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: profile.summary)
                    .lineLimit(10)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Link("View on \(profile.sourceName)", destination: profile.sourceURL)
            case .noMatch:
                Text("No matching description was found in the Mac App Store or Homebrew.")
                    .foregroundStyle(.secondary)
            case .failed:
                Text("The lookup couldn’t finish. Check your connection and try again.")
                    .foregroundStyle(.secondary)
                Button("Try Again", action: startLookup)
            }
            aiResult
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: request) {
            guard let request else { return }
            await lookUp(request)
        }
        .task(id: aiRequest) {
            guard let aiRequest else { return }
            await summarize(aiRequest)
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallAIKeySaved)) { notification in
            if notification.object as? String == aiProvider.rawValue, case .needsKey = aiPhase {
                startAI()
            }
        }
        .onChange(of: aiProvider) {
            if case .ready = aiPhase { return }
            aiRequest = nil
            if case .needsKey = aiPhase {
                startAI()
            } else {
                aiPhase = .cancelled
            }
        }
        .onDisappear {
            request = nil
            phase = .ready
            aiRequest = nil
            aiPhase = .ready
        }
    }

    @ViewBuilder
    private var aiResult: some View {
        switch aiPhase {
        case .ready, .cancelled:
            Button(action: startAI) {
                Label("Summarize with AI", systemImage: "sparkles")
            }
            .help("Search the web with \(aiProvider.name) using this app’s name and bundle ID")
        case .loading:
            HStack {
                ProgressView("Searching and summarizing…").controlSize(.small)
                Spacer()
                Button("Cancel") {
                    aiRequest = nil
                    aiPhase = .cancelled
                }
                .accessibilityLabel("Cancel AI Summary")
            }
        case .found(let summary, let provider):
            Text("AI Summary · \(provider.name)").font(.subheadline.weight(.semibold))
            Text(summary.linkedExplanation)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .needsKey(let message):
            Text(verbatim: message).foregroundStyle(.secondary)
            SettingsLink { Text("Open Settings") }
        case .failed(let message):
            Text(verbatim: message).foregroundStyle(.secondary)
            Button("Try Again", action: startAI)
                .accessibilityLabel("Retry AI Summary")
        }
    }

    private func startLookup() {
        phase = .loading
        request = UUID()
    }

    private func lookUp(_ requestID: UUID) async {
        do {
            let profile = try await AppResearch.lookup(app)
            guard !Task.isCancelled, request == requestID else { return }
            phase = profile.map(Phase.found) ?? .noMatch
            if profile == nil, case .ready = aiPhase { startAI() }
        } catch {
            guard !Task.isCancelled, request == requestID else { return }
            phase = .failed
        }
    }

    private func startAI() {
        aiPhase = .loading
        aiRequest = AIRequest(provider: aiProvider)
    }

    private func summarize(_ request: AIRequest) async {
        guard !Task.isCancelled, aiRequest == request else { return }
        let apiKey: String?
        do {
            apiKey = try AIResearchKeychain.load(for: request.provider)
        } catch {
            guard !Task.isCancelled, aiRequest == request else { return }
            aiPhase = .failed(error.localizedDescription)
            return
        }

        do {
            let summary = try await AIAppResearch.summarize(app, provider: request.provider, apiKey: apiKey)
            guard !Task.isCancelled, aiRequest == request else { return }
            aiPhase = .found(summary, request.provider)
        } catch {
            guard !Task.isCancelled, aiRequest == request else { return }
            let failure = error as? AIAppResearch.Failure ?? .unavailable
            let message = failure.message(for: request.provider)
            switch failure {
            case .missingKey, .rejectedKey: aiPhase = .needsKey(message)
            default: aiPhase = .failed(message)
            }
        }
    }
}

private struct RemovalReview: View {
    let plan: RemovalPlan
    let willQuitRunningApps: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                AppIcon(url: plan.app.url, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Move \(plan.app.name) to Trash?").font(.title2.weight(.semibold))
                    Text("\(itemCountLabel(plan.relatedItems.count + 1)) · \(reviewedTotal(plan))")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Text("These items will move to the Trash. Space remains in use until you empty it.")
                .foregroundStyle(.secondary)
            if willQuitRunningApps {
                Text("Uninstall will ask this app to quit before moving it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !plan.relatedItems.isEmpty {
                Text("Related files are matched by bundle ID. Copies outside the scanned folders may share them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    reviewedItem(plan.app.name, url: plan.app.url, usage: plan.bundleUsage)
                    ForEach(plan.relatedItems) { item in
                        reviewedItem(item.category.rawValue, url: item.url, usage: item.usage)
                        if let note = item.category.note {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 58, idealHeight: min(220, CGFloat(plan.relatedItems.count + 1) * 52),
                   maxHeight: 240)

            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
            }
        }
        .padding(22)
        .frame(width: 490)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func itemCountLabel(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }

    private func reviewedTotal(_ plan: RemovalPlan) -> String {
        plan.selectedUsage.map(diskSize) ?? "Not measured"
    }

    private func reviewedItem(_ name: String, url: URL, usage: DiskUsage?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fontWeight(.medium)
                Text(displayedPath(url))
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Text(usage.map(diskSize) ?? "Not measured").font(.caption).monospacedDigit()
        }
    }
}


private struct BatchRemovalReview: View {
    let batch: RemovalBatch
    let willQuitRunningApps: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Move \(batch.plans.count) apps to Trash?").font(.title2.weight(.semibold))
            Text(batch.totalUsage.map { "Selected to move · \(diskSize($0))" } ?? "Combined size not measured")
                .font(.callout).monospacedDigit()
            Text("Review every path below. Space stays in use until the Trash is emptied.")
                .foregroundStyle(.secondary)
            if willQuitRunningApps {
                Text("Uninstall will ask the selected running apps to quit before moving them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if batch.plans.contains(where: { !$0.relatedItems.isEmpty }) {
                Text("Related files are matched by bundle ID. Copies outside scanned folders may share them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(batch.plans) { plan in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(plan.app.name).fontWeight(.medium)
                            Text(displayedPath(plan.app.url)).textSelection(.enabled)
                            ForEach(plan.relatedItems) { item in
                                Text(displayedPath(item.url)).textSelection(.enabled)
                            }
                            Text(plan.selectedUsage.map(diskSize) ?? "Size not measured")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 80, idealHeight: 260, maxHeight: 360)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}


private struct TrashHistoryView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Removal History").font(.title2.weight(.semibold))
            Text("Select items to put back at their original paths. Changed items and files with occupied original paths stay in the Trash.")
                .foregroundStyle(.secondary)
            Text("If macOS blocks access, reveal the item in Finder and use File → Put Back.")
                .font(.caption).foregroundStyle(.secondary)
            if model.recoveryRecords.isEmpty {
                ContentUnavailableView("No Items Recorded", systemImage: "trash")
                    .frame(minHeight: 130)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.recoveryRecords) { record in
                            HStack {
                                Toggle(isOn: selection(for: record)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(displayedPath(record.original)).textSelection(.enabled)
                                        Text(record.movedAt, format: .dateTime.month().day().hour().minute())
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)
                                Spacer()
                                Button("Reveal in Finder") {
                                    if AppScanner.fileIdentity(at: record.trash) == record.itemIdentity {
                                        model.reveal(record.trash)
                                    } else {
                                        model.recoveryNotice = RemovalNotice(
                                            title: "The Trash item couldn’t be verified",
                                            message: "Open the Trash in Finder to check whether it is still there."
                                        )
                                    }
                                }
                            }
                            .disabled(model.restoring)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 100, idealHeight: 240, maxHeight: 340)
            }
            HStack {
                if model.restoring { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.restoring)
                Button("Put Back") { model.putBack(selected) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || model.restoring)
            }
        }
        .padding(22)
        .frame(width: 555)
        .interactiveDismissDisabled(model.restoring)
        .onChange(of: model.recoveryRecords.map(\.id)) { _, ids in
            selected.formIntersection(ids)
        }
        .alert(item: $model.recoveryNotice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("OK")))
        }
    }

    private func selection(for record: TrashRecoveryRecord) -> Binding<Bool> {
        Binding(get: { selected.contains(record.id) }, set: { value in
            if value { selected.insert(record.id) }
            else { selected.remove(record.id) }
        })
    }
}
