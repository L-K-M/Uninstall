import AppKit
import SwiftUI
import UniformTypeIdentifiers

func diskSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func diskSize(_ usage: DiskUsage) -> String {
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
    let research: AppResearchSession

    @State private var model = AppModel()
    @State private var search = ""
    // Explicit per-item decisions, kept across rescans. An item that has never been
    // decided falls back to its category default, so related files discovered by a
    // later scan are selected the same way as the ones found the first time.
    @State private var checkedByApp: [String: Set<String>] = [:]
    @State private var uncheckedByApp: [String: Set<String>] = [:]
    @State private var partialApprovalsByApp: [String: Set<String>] = [:]
    @State private var showingHistory = false
    @State private var stage = UprootStage()
    @State private var showingAbout = false
    @AppStorage("uproot.hasPulled") private var hasPulled = false
    @AppStorage(AppLens.preferenceKey) private var lens: AppLens = .list
    @State private var readout = DustReadout()
    /// The order apps went into the pan, so the pile grows at the end.
    @State private var panOrder: [String] = []
    /// Apps confirmed from the pan, which tips them out while they move.
    @State private var panRemovalIDs: Set<String> = []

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
                switch lens {
                case .list: appList
                case .wall: dustWall
                }
                Divider()
                statusBar
            }
            .frame(minWidth: 440, idealWidth: 550)

            VStack(spacing: 0) {
                // The receipt waits until the app has dropped into the bin, so the
                // pane doesn't shift under it mid-flight.
                if let receipt = model.receipt, !stage.isInFlight {
                    receiptCard(for: receipt)
                        .transition(.opacity)
                        .task(id: receipt.id) {
                            // The card is the only word on how a removal went, so VoiceOver hears it too.
                            let outcome = receipt.problems.isEmpty ? "" : "Some selected items couldn’t be moved. "
                            AccessibilityNotification.Announcement(outcome + receipt.summary).post()
                        }
                    Divider()
                }
                // On the wall, the pan is the batch selection's home.
                if (!model.checkedApps.isEmpty && lens == .list) || model.tableSelection.count > 1 {
                    removalSelectionControls
                    Divider()
                }
                detailPane
            }
            .animation(.easeOut(duration: 0.22), value: model.receipt != nil && !stage.isInFlight)
            .frame(minWidth: 320, idealWidth: 380, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 770, minHeight: 470)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Picker("View", selection: $lens) {
                    ForEach(AppLens.allCases) { option in
                        Label(option.title, systemImage: option.systemImage).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .help("Show apps as a list (⌘1) or as the Forgotten wall (⌘2)")
            }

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
        .modifier(UprootSync(model: model, stage: stage, moveToTrash: moveToTrashAction,
                             searchFocused: $searchFocused))
        .onChange(of: model.hasCompleteDiscovery) { _, complete in
            if !complete { partialApprovalsByApp.removeAll() }
        }
        .onChange(of: model.removingName == nil) { _, idle in
            if idle { panRemovalIDs = [] }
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
            setDownLiftedApp()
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
        // The selected app is reviewed in place, in the bed; other single-app plans use the sheet.
        .sheet(item: Binding(
            get: { model.pendingPlan.flatMap { $0.app.id == bedAppID ? nil : $0 } },
            set: { plan in
                if plan == nil, bedAppID == nil { model.pendingPlan = nil }
            })) { plan in
            RemovalReview(plan: plan, willQuitRunningApps: model.isRunning(plan.app),
                          cancel: { model.pendingPlan = nil },
                          confirm: {
                              notePanRemoval([plan.app.id])
                              model.confirmRemoval(plan)
                          })
        }
        .sheet(item: $model.pendingBatch) { batch in
            BatchRemovalReview(batch: batch,
                               willQuitRunningApps: batch.plans.contains { model.isRunning($0.app) },
                               cancel: { model.pendingBatch = nil },
                               confirm: {
                                   notePanRemoval(batch.plans.map(\.app.id))
                                   model.confirmBatch(batch)
                               })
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
                model.updateTableSelection(ids, visible: Set(rows.map(\.id)),
                                           extending: !NSEvent.modifierFlags.isDisjoint(with: [.command, .shift]))
                // Choosing an app in the list moves focus out of the search field, as a
                // click in a Finder or Mail list does, so ⌘⌫ and Return act on the app.
                searchFocused = false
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
        .overlay { emptyState(rows) }
    }

    @ViewBuilder
    private func emptyState(_ rows: [AppRow]) -> some View {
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

    // MARK: Forgotten wall

    private var dustWall: some View {
        let rows = visibleRows
        let now = Date.now
        return DustWallView(tiles: rows.map { dustTile(for: $0, now: now) }, selectedIDs: model.tableSelection,
                            pan: panSummary, readout: readout, actions: dustActions, takesFocus: !searchFocused) { id in
            if let row = rows.first(where: { $0.id == id }) { rowActions(for: row) }
        }
        .overlay { emptyState(rows) }
    }

    private func dustTile(for row: AppRow, now: Date) -> DustTileModel {
        let running = model.isRunning(row.app)
        // Hundredths, so the passing of time between two redraws never counts as a change.
        let level = Dust.level(lastOpened: row.lastOpened, isRunning: running, now: now).map { ($0 * 100).rounded() / 100 }
        return DustTileModel(id: row.id, name: row.name, url: row.app.url, side: Dust.side(bytes: row.footprint?.totalBytes),
                             dust: level, lastOpened: row.lastOpened, bytes: row.footprint?.totalBytes,
                             bytesAreComplete: row.footprint?.isComplete ?? false,
                             sizeBucket: UprootStage.sizeBucket(row.footprint?.totalBytes ?? 0),
                             isProtected: row.app.isProtected, isRunning: running,
                             inPan: model.checkedApps.contains(row.id))
    }

    private var dustActions: DustWallActions {
        DustWallActions(
            select: { id in model.tableSelection = id.map { [$0] } ?? [] },
            setInPan: { id, inPan in
                guard model.removingName == nil, let row = model.rows.first(where: { $0.id == id }) else {
                    return model.checkedApps.contains(id)
                }
                model.setChecked(inPan, for: row)
                panOrder.removeAll { $0 == id || !model.checkedApps.contains($0) }
                if model.checkedApps.contains(id) { panOrder.append(id) }
                return model.checkedApps.contains(id)
            },
            review: { model.prepareSelectedRemoval(relatedIDs: checkedFiles) },
            empty: {
                guard model.removingName == nil else { return }
                model.clearCheckedApps()
                panOrder.removeAll()
                SoundBoard.shared.play(.tick, volume: 0.5)
            })
    }

    /// The pan's contents and what reviewing them would move: each app's bundle
    /// plus the related files chosen for it, as in the batch review.
    private var panSummary: DustPanSummary {
        let checked = model.orderedRows.filter { model.checkedApps.contains($0.id) }
        // Apps checked in the list come first, then the ones swept in, in the order they landed.
        let rank = Dictionary(panOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = checked.enumerated()
            .sorted { (rank[$0.element.id] ?? -1, $0.offset) < (rank[$1.element.id] ?? -1, $1.offset) }
            .map(\.element)
        var bytes: Int64 = 0
        var complete = true
        for row in rows {
            guard let footprint = row.footprint else {
                complete = false
                continue
            }
            let chosen = selection(for: row)
            bytes += footprint.bundle.bytes + chosen.selectedBytes
            complete = complete && footprint.bundle.isComplete && chosen.isComplete
        }
        let size = complete || bytes > 0 ? diskSize(DiskUsage(bytes: bytes, isComplete: complete)) : "measuring"
        return DustPanSummary(
            items: rows.map { DustPanItem(id: $0.id, url: $0.app.url,
                                          sizeBucket: UprootStage.sizeBucket($0.footprint?.totalBytes ?? 0)) },
            title: "\(rows.count) \(rows.count == 1 ? "app" : "apps") · \(size)",
            canReview: model.canReviewRemoval,
            canEmpty: model.removingName == nil,
            tipping: model.removingName == nil ? [] : panRemovalIDs)
    }

    /// Confirming apps that are all in the pan tips them out of it while they move.
    private func notePanRemoval(_ ids: [String]) {
        let confirmed = Set(ids)
        panRemovalIDs = lens == .wall && confirmed.isSubset(of: model.checkedApps) ? confirmed : []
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
        .overlay {
            // What the pointer is over on the wall, unless a removal is under way.
            if lens == .wall, model.removingName == nil, model.quittingForRemoval == nil {
                DustReadoutLine(readout: readout)
            }
        }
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

    /// The departing app while it is on its way out (and the hole it leaves until
    /// another app is chosen), otherwise the selected app.
    @ViewBuilder
    private var detailPane: some View {
        if let departed = shownDeparture {
            departedPane(departed)
        } else if let row = model.selectedRow {
            details(for: row)
        } else {
            if model.tableSelection.count <= 1 {
                ContentUnavailableView("Select an App", systemImage: "macwindow",
                                       description: Text("Review its storage and choose what to remove."))
            }
            Spacer(minLength: 0)
        }
    }

    private var shownDeparture: DepartedSubject? {
        guard let departed = stage.departed else { return nil }
        return stage.phase != .gone || model.selectedRow == nil ? departed : nil
    }

    private func details(for row: AppRow) -> some View {
        let plan = model.pendingPlan.flatMap { $0.app.id == row.id ? $0 : nil }
        return VStack(spacing: 0) {
            identityHeader(for: row)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)
            Divider()
            RootBedView(subject: bedSubject(for: row), icon: IconCache.icon(for: row.app.url, points: 128),
                        plan: stage.phase == .lifted ? plan : nil,
                        busyText: nil, showsHint: !hasPulled, returnEnabled: !searchFocused,
                        stage: stage, actions: bedActions(for: row))
                // A new app is a new bed: any drag in progress on the old one ends with it.
                .id(row.id)
            if plan == nil || stage.phase != .lifted {
                Divider()
                controls(for: row)
                    .padding(14)
            }
        }
    }

    /// The bed while an app is on its way to the Trash, and the hole it leaves behind.
    private func departedPane(_ departed: DepartedSubject) -> some View {
        // The hole stays after its app has gone, so a later removal (a batch from
        // the pan, say) can run under it. Name whatever is moving now.
        let busy: String? = if let quitting = model.quittingForRemoval {
            "Asking \(quitting) to quit…"
        } else if let removing = model.removingName {
            "Moving \(removing) to the Trash…"
        } else {
            nil
        }
        let chips = statusChips(app: departed.subject.app, isRunning: departed.subject.isRunning,
                                duplicate: departed.subject.lock == .sharedWithCopy, openVendorUninstaller: nil)
        return VStack(spacing: 0) {
            identityHeader(app: departed.subject.app, chips: chips, research: false)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)
            Divider()
            RootBedView(subject: departed.subject, icon: departed.icon, plan: nil, busyText: busy,
                        showsHint: false, returnEnabled: false, stage: stage, actions: .inert)
        }
    }

    // MARK: Uproot

    /// The app whose plan the bed is reviewing. Only a lifted bed owns a plan; any
    /// other single-app plan (from the batch controls) uses the review sheet.
    private var bedAppID: String? {
        stage.phase == .lifted && stage.departed == nil ? model.selectedRow?.id : nil
    }

    private var moveToTrashAction: MoveToTrashAction? {
        // In a search field with text, ⌘⌫ deletes to the start of the line, so the
        // command steps aside. An empty field has nothing to delete.
        guard !searchFocused || search.isEmpty, stage.phase == .resting, stage.departed == nil, model.pendingPlan == nil,
              model.pendingBatch == nil, !showingHistory, let row = model.selectedRow else { return nil }
        return MoveToTrashAction { triggerUproot(row) }
    }

    private func bedSubject(for row: AppRow) -> RootBedSubject {
        RootBedSubject.make(app: row.app, footprint: row.footprint, selection: selection(for: row),
                            hasCompleteDiscovery: model.hasCompleteDiscovery,
                            hasOtherInstallations: row.hasOtherInstallations, isRunning: model.isRunning(row.app))
    }

    private func triggerUproot(_ row: AppRow) {
        stage.autoUproot(subject: bedSubject(for: row), uproot: { uproot(row) })
    }

    /// Asks the model for a removal plan. The bed lifts the app only when one exists.
    private func uproot(_ row: AppRow) -> UprootResponse {
        if row.app.isProtected { return .refused(RootLock.protectedApp.explanation) }
        if model.isDiscovering { return .refused("Uninstall is still finding apps. Try again in a moment.") }
        // Pulling before the measurement lands would plan the app alone and leave its files behind.
        if row.footprint == nil { return .refused("Still measuring \(row.name)’s related files.") }
        guard model.canReviewRemoval else {
            return .refused(model.removingName != nil ? "Another removal is in progress." : "Finish the current review first.")
        }
        model.prepareRemoval(for: row, relatedIDs: checkedFiles(for: row))
        guard let plan = model.pendingPlan, plan.app.id == row.id else {
            return .refused("\(row.name) changed after the scan. Scan again before removing it.")
        }
        hasPulled = true
        return .lifted(Set(plan.relatedItems.map(\.id)))
    }

    private func bedActions(for row: AppRow) -> RootBedActions {
        RootBedActions(
            uproot: { uproot(row) },
            confirm: {
                guard let plan = model.pendingPlan, plan.app.id == row.id else { return false }
                // An app pulled from the pan tips out of it like a batch does, and an
                // earlier batch that failed at once leaves no stale tipping behind.
                notePanRemoval([plan.app.id])
                model.confirmRemoval(plan)
                return model.removingName != nil
            },
            cancel: {
                if model.pendingPlan?.app.id == row.id { model.pendingPlan = nil }
            },
            toggle: { root in toggleRoot(root, in: row) },
            setMoving: { root, moving in setRoot(root, moving: moving, in: row) },
            scanContainers: { scan(includingContainers: true) },
            selectAll: {
                selectAll(row.footprint?.relatedItems ?? [], in: row)
                SoundBoard.shared.play(.tick, volume: 0.5)
            },
            selectDefaults: {
                checkedByApp[row.id] = nil
                uncheckedByApp[row.id] = nil
                partialApprovalsByApp[row.id] = nil
                SoundBoard.shared.play(.tick, volume: 0.5)
            },
            selectNone: {
                selectNone(row.footprint?.relatedItems ?? [], in: row)
                SoundBoard.shared.play(.tick, volume: 0.5)
            }
        )
    }

    private func toggleRoot(_ root: BedRoot, in row: AppRow) {
        setRoot(root, moving: !selection(for: row).selectedIDs.contains(root.id), in: row)
    }

    private func setRoot(_ root: BedRoot, moving: Bool, in row: AppRow) {
        let current = selection(for: row)
        let updated = moving ? current.selecting(root.item) : current.deselecting(root.item)
        checkedByApp[row.id] = updated.checked
        uncheckedByApp[row.id] = updated.unchecked
        partialApprovalsByApp[row.id] = updated.partialApprovals
        SoundBoard.shared.play(.tick, volume: 0.55)
        replanIfLifted(row)
    }

    /// While an app is lifted, a change of choice rebuilds the plan, so the manifest
    /// and the confirmation always describe the same set of files.
    private func replanIfLifted(_ row: AppRow) {
        guard let plan = model.pendingPlan, plan.app.id == row.id else { return }
        model.pendingPlan = nil
        model.prepareRemoval(for: row, relatedIDs: checkedFiles(for: row))
        if let replanned = model.pendingPlan, replanned.app.id == row.id {
            stage.planChanged(Set(replanned.relatedItems.map(\.id)))
        } else {
            stage.replant()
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
        identityHeader(app: row.app, chips: statusChips(for: row), research: true)
    }

    /// Name, version and path, plus status chips. The departing pane uses the same
    /// header so the bed below it doesn't jump when an app is confirmed.
    private func identityHeader(app: InstalledApp, chips: [AppStatusChip], research: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.title2.weight(.semibold))
                        .textSelection(.enabled)
                    Text([app.version.map { "Version \($0)" }, displayedPath(app.url)]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button {
                    showingAbout.toggle()
                } label: {
                    Label("About", systemImage: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("What this app is, from the Mac App Store, Homebrew or a web search")
                .opacity(research ? 1 : 0)
                .disabled(!research)
                .popover(isPresented: $showingAbout, arrowEdge: .bottom) {
                    AppResearchPanel(app: app, research: self.research)
                        .padding(16)
                        .frame(width: 340)
                }
            }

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
        statusChips(app: row.app, isRunning: model.isRunning(row.app), duplicate: row.hasOtherInstallations,
                    openVendorUninstaller: { model.openVendorUninstaller(for: row) })
    }

    private func statusChips(app: InstalledApp, isRunning: Bool, duplicate: Bool,
                             openVendorUninstaller: (() -> Void)?) -> [AppStatusChip] {
        var chips: [AppStatusChip] = []
        if app.isProtected {
            chips.append(AppStatusChip(title: "Protected", systemImage: "lock",
                                       explanation: "Uninstall shows this app’s size but will not move it."))
        }
        if isRunning {
            chips.append(AppStatusChip(title: "Running", systemImage: "play",
                                       explanation: "Uninstall will ask this app to quit when you confirm removal."))
        }
        if duplicate {
            chips.append(AppStatusChip(title: "Duplicate install", systemImage: "rectangle.2.onrectangle",
                                       explanation: "Another installed copy uses the same bundle ID, so related files are shared and cannot be removed."))
        }
        if app.vendorUninstaller != nil {
            chips.append(AppStatusChip(title: "Vendor uninstaller", systemImage: "wrench.and.screwdriver",
                                       explanation: "The vendor ships an uninstaller for this app. Click to open it.",
                                       action: openVendorUninstaller))
        }
        return chips
    }

    // MARK: Related-file choices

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
        let blocked = row.app.isProtected || !model.canReviewRemoval || stage.phase != .resting

        // The bed above already explains locks and running apps, so the footer
        // carries only the total and the actions.
        return VStack(alignment: .leading, spacing: 8) {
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
                .accessibilityLabel("Show in Finder")
                .disabled(model.removingName != nil)

                Button("Move to Trash…") { triggerUproot(row) }
                    .buttonStyle(.borderedProminent)
                    .help("Review exactly what moves to the Trash (⌘⌫)")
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
        setDownLiftedApp()
        guard model.pendingPlan == nil, model.pendingBatch == nil, model.removingName == nil, !showingHistory else { return }
        partialApprovalsByApp.removeAll()
        model.receipt = nil
        model.refresh(includingContainers: includingContainers)
    }

    /// A scan or Put Back changes what the bed's review was built from, so an app
    /// lifted out of the bed goes back first, as if you had chosen Keep. The bed's
    /// review is not modal, so these commands are still in reach while it is open.
    private func setDownLiftedApp() {
        guard let plan = model.pendingPlan, model.pendingBatch == nil,
              plan.app.id == stage.subjectID, stage.phase == .lifted || stage.phase == .straining else { return }
        model.pendingPlan = nil
        stage.replant()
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
    let research: AppResearchSession

    @AppStorage(AIResearchProvider.preferenceKey) private var aiProvider: AIResearchProvider = .openAI

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch research.phase(for: app) {
            case .idle, .lookingUp:
                ProgressView("Checking the Mac App Store and Homebrew…").controlSize(.small)
            case .needsSummary:
                summaryButton
            case .catalogUnavailable:
                Text("The catalog lookup couldn’t finish.").foregroundStyle(.secondary)
                summaryButton
            case .summarizing:
                HStack {
                    ProgressView("Searching and summarizing…").controlSize(.small)
                    Spacer()
                    Button("Cancel") { research.cancelSummary(app) }
                }
            case .catalog(let profile):
                Text(verbatim: profile.title).font(.subheadline.weight(.semibold))
                if let publisher = profile.publisher {
                    Text(verbatim: publisher).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: profile.summary)
                    .lineLimit(10)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Link("View on \(profile.sourceName)", destination: profile.sourceURL)
            case .summary(let summary, let provider):
                Text("AI Summary · \(provider.name)").font(.subheadline.weight(.semibold))
                Text(summary.linkedExplanation)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            case .needsKey(let provider, let message) where provider == aiProvider:
                Text(verbatim: message).foregroundStyle(.secondary)
                HStack {
                    SettingsLink { Text("Open Settings") }
                    Button("Try Again", action: summarize)
                }
            case .needsKey:
                summaryButton
            case .failed(let message):
                Text(verbatim: message).foregroundStyle(.secondary)
                Button("Try Again", action: summarize)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: AppResearchSession.Subject(app)) {
            guard !Task.isCancelled else { return }
            research.lookUpIfNeeded(app)
        }
        .onReceive(NotificationCenter.default.publisher(for: .uninstallAIKeySaved)) { notification in
            if notification.object as? String == aiProvider.rawValue,
               case .needsKey(let provider, _) = research.phase(for: app), provider == aiProvider {
                summarize()
            }
        }
    }

    private var summaryButton: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: summarize) {
                Label("What is this?", systemImage: "questionmark.circle")
            }
            Text("Ask \(aiProvider.name) to search the web using this app’s name and bundle ID.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func summarize() {
        research.summarize(app, provider: aiProvider)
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


/// Keeps the Uproot bed in step with the model: a new selection puts any lifted
/// app back, and a finished removal tells the bed whether the app actually left.
private struct UprootSync: ViewModifier {
    let model: AppModel
    let stage: UprootStage
    let moveToTrash: MoveToTrashAction?
    let searchFocused: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        content
            .onAppear { stage.present(model.selectedRow?.id) }
            .onChange(of: model.selectedRow?.id) { old, new in
                if let plan = model.pendingPlan, plan.app.id == old, [.lifted, .straining].contains(stage.phase) {
                    model.pendingPlan = nil
                }
                stage.present(new)
            }
            // Watch the combined condition, not `removingName` alone: a removal that
            // starts and fails within one frame never shows a change of name.
            .onChange(of: stage.phase == .departing && model.removingName == nil) { _, finished in
                guard finished, let departed = stage.departed else { return }
                let stillPresent = departed.movedRootIDs.filter { AppScanner.fileIdentity(at: URL(fileURLWithPath: $0)) != nil }
                stage.removalFinished(appRemoved: !model.rows.contains { $0.id == departed.subject.app.id },
                                      stillPresent: Set(stillPresent))
            }
            .onChange(of: stage.phase == .lifted) { _, lifted in
                // Return confirms the manifest; it must not be swallowed by the search field.
                if lifted { searchFocused.wrappedValue = false }
            }
            .onChange(of: stage.phase) { _, phase in
                // The selection may have changed while an app was on its way out.
                guard phase == .gone || phase == .resting, let id = model.selectedRow?.id,
                      id != stage.subjectID else { return }
                stage.present(id)
            }
            .onChange(of: restoredDepartureID) { _, id in
                // Put Back (or a rescan) brought the departed app back, so the hole it
                // left is no longer true. Show it planted again, as Finder selects an
                // item it puts back, unless other apps have been chosen since.
                guard let id else { return }
                if model.tableSelection.isEmpty {
                    model.tableSelection = [id]
                } else {
                    stage.present(model.selectedRow?.id)
                }
            }
            .focusedSceneValue(\.moveToTrash, moveToTrash)
    }

    /// The app whose hole the bed is showing, once it is back in the list.
    private var restoredDepartureID: String? {
        guard stage.phase == .gone, let id = stage.departed?.subject.app.id,
              model.rows.contains(where: { $0.id == id }) else { return nil }
        return id
    }
}
