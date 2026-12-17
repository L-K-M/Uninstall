import AppKit
import SwiftUI

/// What the bed can ask for. Every closure goes through the same model calls the
/// rest of the app uses; the bed never moves a file itself.
struct RootBedActions {
    var uproot: () -> UprootResponse
    var confirm: () -> Bool
    var cancel: () -> Void
    var toggle: (BedRoot) -> Void
    /// Sets whether a root moves, from the manifest's checkboxes.
    var setMoving: (BedRoot, Bool) -> Void
    var scanContainers: () -> Void
    var selectAll: () -> Void
    var selectDefaults: () -> Void
    var selectNone: () -> Void

    static var inert: Self {
        Self(uproot: { .refused("") }, confirm: { false }, cancel: {}, toggle: { _ in }, setMoving: { _, _ in },
             scanContainers: {}, selectAll: {}, selectDefaults: {}, selectNone: {})
    }
}

/// The Uproot bed: the selected app planted on a ground line, its related files
/// drawn as roots in soil strata ordered by risk. Drag the icon up (or press ⌘⌫)
/// to lift it out and review exactly what moves to the Trash.
struct RootBedView: View {
    let subject: RootBedSubject
    let icon: NSImage
    /// The model's pending plan for this app, present only while it is under review.
    let plan: RemovalPlan?
    let busyText: String?
    let showsHint: Bool
    let returnEnabled: Bool
    let stage: UprootStage
    let actions: RootBedActions

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cursorPushed = false

    private var phase: UprootStage.Phase { stage.phase }
    private var inSoil: Bool { phase == .resting || phase == .straining }

    var body: some View {
        GeometryReader { proxy in
            let layout = RootBedLayout(width: proxy.size.width, minHeight: proxy.size.height, roots: subject.roots)
            let palette = SoilPalette(colorScheme, contrast: contrast)
            // One ScrollView at every height: lifting hides the footer and changes the
            // pane's height, and swapping views then would drop the drag in progress.
            // Only a short window with many roots scrolls. Lifting scrolls back to
            // the top so the app and the manifest line up.
            ScrollViewReader { scroller in
                ScrollView(.vertical) {
                    bed(layout: layout, palette: palette)
                }
                .scrollDisabled(!(inSoil || phase == .gone) || layout.size.height <= proxy.size.height + 1)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: phase) { _, newPhase in
                    if newPhase != .resting { scroller.scrollTo("bedTop", anchor: .top) }
                }
            }
            .overlay(alignment: .top) {
                if let plan, phase == .lifted {
                    UprootManifest(subject: subject, plan: plan, returnEnabled: returnEnabled,
                                   setMoving: actions.setMoving,
                                   keep: {
                                       actions.cancel()
                                       stage.replant()
                                   },
                                   confirm: { stage.depart(subject: subject, icon: icon, confirm: actions.confirm) })
                        .padding(.top, layout.groundY + 10)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .linear(duration: 0.1) : .spring(response: 0.32, dampingFraction: 0.86), value: phase == .lifted)
        }
        .onDisappear { releaseCursor() }
    }

    private func bed(layout: RootBedLayout, palette: SoilPalette) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: 1, height: 1).id("bedTop")
            canvas(layout: layout, palette: palette)
            strataLabels(layout: layout)
            airZone(layout: layout)
            tags(layout: layout, palette: palette)
            binHandle(layout: layout)
            iconHandle(layout: layout)
            readout(layout: layout)
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .coordinateSpace(name: "bed")
    }

    // MARK: Canvas

    private func canvas(layout: RootBedLayout, palette: SoilPalette) -> some View {
        // Read observed state here so a change redraws the canvas even while the timeline is paused.
        let hovered = stage.hoveredRootID
        let animating = stage.isAnimating
        let reduceMotion = reduceMotion
        return TimelineView(.animation(minimumInterval: nil, paused: !animating)) { timeline in
            // A Canvas redraws only when its inputs change. The simulation lives in
            // the stage, so the frame date is the input that changes on every tick.
            let frame = timeline.date
            Canvas { context, _ in
                _ = frame
                stage.render(into: &context, subject: subject, layout: layout, image: icon, palette: palette,
                             hovered: hovered, reduceMotion: reduceMotion)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .accessibilityHidden(true)
    }

    // MARK: Labels

    private func strataLabels(layout: RootBedLayout) -> some View {
        ForEach(layout.bands, id: \.stratum) { band in
            let members = subject.roots.filter { $0.stratum == band.stratum }
            let moving = members.filter(\.chosen).count
            HStack(spacing: 6) {
                Text(band.stratum.title.uppercased())
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(0.9)
                Text(band.stratum.note)
                    .font(.system(size: 10))
                    .opacity(0.78)
                if !members.isEmpty, inSoil, subject.lock == nil {
                    Text("· \(moving) of \(members.count) move")
                        .font(.system(size: 10).monospacedDigit())
                        .opacity(0.78)
                }
            }
            .lineLimit(1)
            .foregroundStyle(Color.white.opacity(0.92))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color(.sRGB, red: 0.08, green: 0.06, blue: 0.05,
                                             opacity: contrast == .increased ? 0.7 : 0.42)))
            .offset(x: RootBedLayout.margin - 6, y: band.top + 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }

    private func airZone(layout: RootBedLayout) -> some View {
        let rest = layout.restIconCenter
        let leftWidth = max(80, rest.x - RootBedLayout.iconSize / 2 - RootBedLayout.margin - 12)
        return ZStack(alignment: .topLeading) {
            if inSoil {
                // Top left: why nothing can be chosen, or how to start.
                Group {
                    if let lock = subject.lock {
                        Label(lock.explanation, systemImage: "lock")
                    } else if showsHint {
                        Text("Drag the icon up to see what comes with it.")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: leftWidth, alignment: .topLeading)
                .offset(x: RootBedLayout.margin, y: 12)

                // Next to the icon: the bundle's own size.
                VStack(alignment: .trailing, spacing: 1) {
                    Text("App bundle").font(.caption2).foregroundStyle(.secondary)
                    Text(subject.bundleUsage.map(diskSize) ?? "Measuring…")
                        .font(.caption.weight(.medium)).monospacedDigit()
                }
                .frame(width: 96, alignment: .trailing)
                .position(x: rest.x - RootBedLayout.iconSize / 2 - 14 - 48, y: layout.groundY - 20)
                .accessibilityElement(children: .combine)

                if subject.isRunning {
                    VStack(alignment: .leading, spacing: 1) {
                        Label("Running", systemImage: "circle.fill")
                            .labelStyle(RunningLabelStyle())
                            .font(.caption2.weight(.medium))
                        Text("Quits when moved").font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(width: 96, alignment: .leading)
                    .position(x: rest.x + RootBedLayout.iconSize / 2 + 12 + 48, y: layout.groundY - 20)
                    .accessibilityElement(children: .combine)
                }

                if subject.lock == nil, subject.roots.contains(where: { $0.availability.isChoosable }), phase == .resting {
                    HStack(spacing: 10) {
                        Button("All", action: actions.selectAll)
                        Button("Defaults", action: actions.selectDefaults)
                        Button("None", action: actions.selectNone)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Choose which related files move with the app")
                    .frame(width: layout.size.width - 2 * RootBedLayout.margin, alignment: .trailing)
                    .offset(x: RootBedLayout.margin, y: 10)
                }
            }
        }
    }

    private func tags(layout: RootBedLayout, palette: SoilPalette) -> some View {
        let movedAway = stage.departed?.movedRootIDs ?? []
        return ForEach(subject.roots) { root in
            if let tip = layout.tips[root.id], tagVisible(root, movedAway: movedAway) {
                Button { activate(root) } label: {
                    RootTag(root: root, state: tagState(root), hovered: stage.hoveredRootID == root.id)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Dim only what can never be changed here, not everything mid-gesture.
                .disabled(!(root.availability.isChoosable || root.availability == .unmeasured) || !inSoil)
                .onHover { inside in
                    if inside {
                        stage.hoveredRootID = root.id
                    } else if stage.hoveredRootID == root.id {
                        stage.hoveredRootID = nil
                    }
                }
                .help(displayedPath(root.item.url))
                .position(tip.tagCenter)
                .accessibilityLabel("\(root.label), \(sizeLabel(root))")
                .accessibilityValue(tagState(root).word)
                .accessibilityHint(accessibilityHint(root))
                .accessibilityRemoveTraits(isInteractive(root) ? [] : .isButton)
            }
        }
    }

    private func tagVisible(_ root: BedRoot, movedAway: Set<String>) -> Bool {
        switch phase {
        case .resting, .straining: true
        case .lifted: false
        case .departing, .swallowing, .gone: !movedAway.contains(root.id)
        }
    }

    private func tagState(_ root: BedRoot) -> RootTag.State {
        if !inSoil { return phase == .gone ? .stayed : .stays }
        switch root.availability {
        case .locked: return .locked
        case .unavailable: return .unavailable
        case .unmeasured: return .unmeasured
        case .explicitOnly: return root.chosen ? .moves : .partlyUnreadable
        case .selectable: return root.chosen ? .moves : .stays
        }
    }

    private func isInteractive(_ root: BedRoot) -> Bool {
        phase == .resting && (root.availability.isChoosable || root.availability == .unmeasured)
    }

    private func activate(_ root: BedRoot) {
        guard isInteractive(root) else { return }
        if root.availability == .unmeasured {
            actions.scanContainers()
        } else {
            actions.toggle(root)
        }
    }

    private func accessibilityHint(_ root: BedRoot) -> String {
        let path = displayedPath(root.item.url)
        switch root.availability {
        case .unmeasured: return "\(path). Not measured yet. Activate to scan app containers."
        case .unavailable: return "\(path). Couldn’t be verified, so it stays."
        case .locked: return "\(path). \(subject.lock?.explanation ?? "")"
        case .explicitOnly: return "\(path). Some contents couldn’t be read. Activate to move it anyway."
        case .selectable: return "\(path). \(root.item.category.note ?? root.stratum.note). Activate to change."
        }
    }

    private func sizeLabel(_ root: BedRoot) -> String {
        root.item.needsContainerScan ? "not measured" : diskSize(root.item.usage)
    }

    // MARK: Handles

    private func iconHandle(layout: RootBedLayout) -> some View {
        let center = phase == .lifted ? layout.liftedIconCenter : layout.restIconCenter
        let available = phase == .resting || phase == .straining || phase == .lifted
        return Color.clear
            .frame(width: 84, height: 84)
            .contentShape(Rectangle())
            .onTapGesture { stage.tug() }
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .named("bed"))
                    .onChanged { value in
                        if !cursorPushed {
                            NSCursor.closedHand.push()
                            cursorPushed = true
                        }
                        stage.dragChanged(value.translation, subject: subject, uproot: actions.uproot)
                    }
                    .onEnded { _ in
                        releaseCursor()
                        stage.dragEnded(subject: subject, icon: icon, confirm: actions.confirm,
                                        cancel: actions.cancel)
                    }
            )
            .onHover { inside in
                guard !stage.isDragging else { return }
                if inside, !cursorPushed, available {
                    NSCursor.openHand.push()
                    cursorPushed = true
                } else if !inside {
                    releaseCursor()
                }
            }
            .position(center)
            .allowsHitTesting(available)
            .accessibilityElement()
            .accessibilityLabel(subject.app.name)
            .accessibilityValue("App bundle, \(subject.bundleUsage.map(diskSize) ?? "measuring")")
            .accessibilityHint(iconHint)
            .accessibilityActions {
                if phase == .resting {
                    Button("Review Removal") { stage.autoUproot(subject: subject, uproot: actions.uproot) }
                }
            }
    }

    private var iconHint: String {
        switch phase {
        case .resting, .straining: "Drag up, or use Review Removal, to see what moves to the Trash."
        case .lifted: "Lifted for review. Use the list below to move it to the Trash or keep it."
        case .departing: "Moving to the Trash."
        case .swallowing, .gone: "Moved to the Trash."
        }
    }

    private func releaseCursor() {
        guard cursorPushed else { return }
        NSCursor.pop()
        cursorPushed = false
    }

    private func binHandle(layout: RootBedLayout) -> some View {
        Color.clear
            .frame(width: layout.binFrame.width + 18, height: layout.binFrame.height + 22)
            .contentShape(Rectangle())
            .onTapGesture {
                guard phase == .lifted else { return }
                stage.depart(subject: subject, icon: icon, confirm: actions.confirm)
            }
            .help(phase == .lifted ? "Move to Trash" : "Trash: pull an app up, then drop it here")
            .position(x: layout.binFrame.midX, y: layout.binFrame.midY - 6)
            .accessibilityElement()
            .accessibilityLabel("Trash")
            .accessibilityHint("Moves the app and the files listed as moving to the Trash.")
            .accessibilityHidden(phase != .lifted)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Move to Trash") {
                if phase == .lifted { stage.depart(subject: subject, icon: icon, confirm: actions.confirm) }
            }
    }

    // MARK: Readout

    private func readout(layout: RootBedLayout) -> some View {
        HStack(spacing: 6) {
            if let busyText {
                ProgressView().controlSize(.mini)
                Text(busyText)
            } else if let id = stage.hoveredRootID, let root = subject.roots.first(where: { $0.id == id }) {
                Text(displayedPath(root.item.url)).truncationMode(.middle)
                Text("· \(sizeLabel(root)) · \(root.item.category.note ?? root.stratum.note)")
                    .layoutPriority(-1)
            } else if let message = stage.message {
                Image(systemName: "info.circle")
                Text(message)
            } else {
                Text(summary)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .foregroundStyle(Color.white.opacity(0.86))
        .frame(width: layout.size.width - 2 * RootBedLayout.margin)
        .position(x: layout.size.width / 2, y: layout.readoutY)
        .accessibilityElement(children: .combine)
    }

    private var summary: String {
        if phase == .gone {
            let stayed = subject.roots.count - (stage.departed?.movedRootIDs.count ?? 0)
            switch stayed {
            case 0: return "Nothing it left behind is still here."
            case 1: return "1 related item stayed where it was."
            default: return "\(stayed) related items stayed where they were."
            }
        }
        if !subject.isMeasured { return "Measuring related files…" }
        if subject.roots.isEmpty {
            return subject.app.isProtected ? "Storage covers the app bundle only." : "No related files found in your Library."
        }
        let moving = subject.chosenRoots.count
        let total = subject.roots.count
        if total == 1 { return moving == 1 ? "1 related item, moving with the app" : "1 related item, staying" }
        return "\(moving) of \(total) related items \(moving == 1 ? "moves" : "move") with the app"
    }
}

/// The label under a root's tip.
private struct RootTag: View {
    enum State {
        case moves, stays, partlyUnreadable, unmeasured, unavailable, locked, stayed

        var word: String {
            switch self {
            case .moves: "moves"
            case .stays: "stays"
            case .partlyUnreadable: "partly unreadable"
            case .unmeasured: "not measured"
            case .unavailable: "unavailable"
            case .locked: "stays"
            case .stayed: "stayed"
            }
        }

        var symbol: String {
            switch self {
            case .moves: "checkmark.circle.fill"
            case .stays, .stayed: "circle"
            case .partlyUnreadable: "exclamationmark.circle"
            case .unmeasured: "questionmark.circle"
            case .unavailable, .locked: "lock.fill"
            }
        }
    }

    let root: BedRoot
    let state: State
    let hovered: Bool

    var body: some View {
        let moving = state == .moves
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Image(systemName: state.symbol).imageScale(.small)
                Text(root.label).font(.caption.weight(.semibold))
            }
            Text("\(root.item.needsContainerScan ? "—" : diskSize(root.item.usage)) · \(state.word)")
                .font(.caption2)
                .monospacedDigit()
                .opacity(moving ? 1 : 0.8)
        }
        .lineLimit(1)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .frame(maxWidth: RootBedLayout.tagSize.width, alignment: .leading)
        .foregroundStyle(Color.white.opacity(moving ? 0.97 : 0.85))
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color(.sRGB, red: 0.08, green: 0.06, blue: 0.05, opacity: hovered ? 0.88 : 0.76)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .strokeBorder(Color.white.opacity(moving ? 0.75 : 0.35),
                          style: StrokeStyle(lineWidth: hovered ? 1.5 : 1, dash: moving ? [] : [3, 2.5])))
        .fixedSize()
    }
}

private struct RunningLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(.green).imageScale(.small)
            configuration.title
        }
    }
}

/// The review that appears once an app is lifted out: every path that moves, every
/// path that stays, and the two outcomes. It reads from the model's pending plan,
/// so what it lists is exactly what `confirmRemoval` will move.
struct UprootManifest: View {
    let subject: RootBedSubject
    let plan: RemovalPlan
    let returnEnabled: Bool
    let setMoving: (BedRoot, Bool) -> Void
    let keep: () -> Void
    let confirm: () -> Void

    /// Row order, fixed when the manifest opens: what moved at the lift first, then
    /// the rest. Ticking a box never moves its row out from under the pointer, so a
    /// second click on the same spot undoes the first.
    @State private var order: [String] = []

    var body: some View {
        let movingIDs = Set(plan.relatedItems.map(\.id))
        let rows = ordered(movingIDs: movingIDs)
        let count = plan.relatedItems.count + 1
        let staying = subject.roots.count - plan.relatedItems.count

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Move \(plan.app.name) to the Trash?")
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(plan.selectedUsage.map(diskSize) ?? "Not measured")
                    .font(.headline)
                    .monospacedDigit()
            }
            Text("\(Self.tally(moving: count, staying: staying)). The space is freed when you empty the Trash.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if subject.isRunning {
                Label("Uninstall will ask \(plan.app.name) to quit first.", systemImage: "power")
                    .font(.caption)
            }

            let list = VStack(alignment: .leading, spacing: 7) {
                appRow
                ForEach(rows) { row($0, moving: movingIDs.contains($0.id)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ViewThatFits(in: .vertical) {
                list
                ScrollView { list }
            }

            if !movingIDs.isEmpty {
                Text("Related files are matched by bundle ID. Copies outside the scanned folders may share them.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Keep \(plan.app.name)", action: keep)
                    .keyboardShortcut(.cancelAction)
                    .lineLimit(1)
                Button("Move to Trash", role: .destructive, action: confirm)
                    .keyboardShortcut(returnEnabled ? .defaultAction : nil)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .onAppear {
            order = ordered(movingIDs: movingIDs).map(\.id)
            // The manifest appears where you weren't looking; tell VoiceOver what it asks.
            let tally = Self.tally(moving: count, staying: staying)
            AccessibilityNotification.Announcement("\(plan.app.name) is lifted out. \(tally). Press Return to move it to the Trash, or Escape to keep it.").post()
        }
    }

    /// "3 items move and 7 stay".
    static func tally(moving: Int, staying: Int) -> String {
        let moves = "\(moving) \(moving == 1 ? "item moves" : "items move")"
        return staying > 0 ? "\(moves) and \(staying) \(staying == 1 ? "stays" : "stay")" : moves
    }

    private func ordered(movingIDs: Set<String>) -> [BedRoot] {
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        // Before the first appearance (and for roots a rescan adds later), sort as the
        // bed does: chosen first, then shallow to deep, largest first.
        return subject.roots.sorted { left, right in
            switch (rank[left.id], rank[right.id]) {
            case let (l?, r?): return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): break
            }
            let leftMoving = movingIDs.contains(left.id)
            if leftMoving != movingIDs.contains(right.id) { return leftMoving }
            if left.stratum != right.stratum { return left.stratum < right.stratum }
            return left.bytes != right.bytes ? left.bytes > right.bytes : left.id < right.id
        }
    }

    private var appRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(nsImage: IconCache.icon(for: plan.app.url))
                .resizable()
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(plan.app.name).font(.callout.weight(.medium))
                Text(displayedPath(plan.app.url))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 6)
            Text(plan.bundleUsage.map(diskSize) ?? "Not measured").font(.caption).monospacedDigit()
        }
    }

    private func row(_ root: BedRoot, moving: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if root.availability.isChoosable {
                Toggle(isOn: Binding(get: { moving }, set: { setMoving(root, $0) })) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .accessibilityLabel("Move \(root.label)")
            } else {
                Image(systemName: "lock.fill")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(root.label).font(.callout.weight(moving ? .medium : .regular))
                Text(displayedPath(root.item.url))
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
                if let reason = stayReason(root), !moving {
                    Text(reason).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 1) {
                Text(root.item.needsContainerScan ? "Not measured" : diskSize(root.item.usage))
                    .font(.caption).monospacedDigit()
                if !moving {
                    Text("Stays").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .opacity(moving ? 1 : 0.78)
    }

    private func stayReason(_ root: BedRoot) -> String? {
        switch root.availability {
        case .locked: subject.lock?.explanation
        case .unmeasured: "Not measured. Scan including app containers to include it."
        case .unavailable: "Couldn’t be verified."
        case .explicitOnly: "Some contents couldn’t be read. Tick it to move it anyway."
        case .selectable: root.item.category.note
        }
    }
}

// MARK: - ⌘⌫

/// The window's "Move to Trash…" command, published only while it can run.
struct MoveToTrashAction {
    let perform: () -> Void
}

struct MoveToTrashActionKey: FocusedValueKey {
    typealias Value = MoveToTrashAction
}

extension FocusedValues {
    var moveToTrash: MoveToTrashAction? {
        get { self[MoveToTrashActionKey.self] }
        set { self[MoveToTrashActionKey.self] = newValue }
    }
}

struct UprootCommands: Commands {
    @FocusedValue(\.moveToTrash) private var moveToTrash
    @AppStorage(SoundBoard.preferenceKey) private var soundEffects = true

    var body: some Commands {
        CommandGroup(after: .saveItem) {
            Divider()
            Button("Move to Trash…") { moveToTrash?.perform() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(moveToTrash == nil)
        }
        CommandGroup(after: .toolbar) {
            Toggle("Sound Effects", isOn: $soundEffects)
        }
    }
}
