import AppKit
import SwiftUI

/// One app as the Forgotten wall draws it. Plain values, so a tile redraws only
/// when something it shows has changed. The wall rebuilds every model whenever
/// the scan reports, so the text is formatted only when a tile actually draws it.
struct DustTileModel: Identifiable, Equatable {
    let id: String
    let name: String
    let url: URL
    let side: CGFloat
    /// 0...1 in hundredths; nil when the last-opened date is unknown.
    let dust: Double?
    let lastOpened: Date?
    /// The footprint in bytes; nil while the app is still being measured.
    let bytes: Int64?
    let bytesAreComplete: Bool
    let sizeBucket: Int
    let isProtected: Bool
    let isRunning: Bool
    let inPan: Bool

    var kind: DustSweep.Kind {
        if isProtected { return .protected }
        return (dust ?? 0) > 0 ? .dusty : .clean
    }

    /// "Last opened 14 months ago".
    var age: String { Dust.readout(lastOpened: lastOpened, isRunning: isRunning, now: .now) }

    var size: String { bytes.map { diskSize(DiskUsage(bytes: $0, isComplete: bytesAreComplete)) } ?? "Measuring…" }

    var readout: String { "\(name) · \(age) · \(size)" }

    var accessibilityValue: String {
        var parts = [age, size]
        if isProtected { parts.append("part of macOS") }
        if inPan { parts.append("in the pan") }
        return parts.joined(separator: ", ")
    }
}

struct DustPanItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let sizeBucket: Int
}

/// The pan as the model sees it: the checked apps and what moving them would free.
struct DustPanSummary: Equatable {
    let items: [DustPanItem]
    /// "6 apps · 23.4 GB".
    let title: String
    let canReview: Bool
    /// False while any removal runs: the pan can't change until it ends.
    let canEmpty: Bool
    /// Apps on their way from the pan to the Trash.
    let tipping: Set<String>
}

/// What the wall can ask for. Every closure goes through the same model calls as
/// the table: the pan is the batch selection, and nothing moves without review.
struct DustWallActions {
    var select: (String?) -> Void
    /// Puts an app in the pan or takes it out. Returns whether it is in the pan now.
    var setInPan: (String, Bool) -> Bool
    var review: () -> Void
    var empty: () -> Void
}

enum DustSpace {
    static let lens = "dustLens"
    static let wall = "dustWall"
}

/// The Forgotten wall: every app as a tile sized by its footprint and dusted by
/// the time since it was last opened. Hover to wipe a streak through the dust;
/// hold Option and drag to sweep dusty apps into the pan below, which is the
/// batch selection.
struct DustWallView<Menu: View>: View {
    let tiles: [DustTileModel]
    let selectedIDs: Set<String>
    let pan: DustPanSummary
    let readout: DustReadout
    let actions: DustWallActions
    /// False while you are typing in the search field, so switching lenses
    /// doesn't take the field away from you.
    let takesFocus: Bool
    @ViewBuilder let menu: (String) -> Menu

    @State private var broom = BroomBoard()
    @State private var flights = FlightBoard()
    @State private var bounces: [String: TileBounce] = [:]
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = DustPalette(colorScheme, contrast: contrast)
        let models = Dictionary(tiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        VStack(spacing: 0) {
            ScrollViewReader { scroller in
                GeometryReader { proxy in
                    let layout = DustWallLayout(width: proxy.size.width, items: tiles.map { ($0.id, $0.side) })
                    ScrollView(.vertical) {
                        wall(layout: layout, models: models, palette: palette, minHeight: proxy.size.height)
                    }
                    .focusable()
                    .focused($focused)
                    .focusEffectDisabled()
                    .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .space]) { press in
                        handleKey(press.key, layout: layout, models: models, scroller: scroller)
                    }
                }
            }
            Divider()
            DustPan(summary: pan, hidden: flights.flying, landCount: flights.landCount, palette: palette,
                    reduceMotion: reduceMotion, review: actions.review, empty: actions.empty,
                    reportPile: { flights.pile = $0 })
        }
        .coordinateSpace(name: DustSpace.lens)
        .overlay { FlightLayer(flights: flights).allowsHitTesting(false) }
        .onAppear { if takesFocus { focused = true } }
        .onDisappear { readout.reset() }
    }

    // MARK: Wall

    private func wall(layout: DustWallLayout, models: [String: DustTileModel], palette: DustPalette,
                      minHeight: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    focused = true
                    actions.select(nil)
                }
            TilePlacement(size: layout.size) {
                ForEach(layout.tiles) { tile in
                    if let model = models[tile.id] {
                        tileView(model, frame: tile.frame, palette: palette, layout: layout)
                            .layoutValue(key: TileFrame.self, value: tile.frame)
                    }
                }
            }
            BroomLayer(broom: broom, palette: palette)
                .allowsHitTesting(false)
        }
        .frame(width: layout.size.width, height: max(layout.size.height, minHeight), alignment: .topLeading)
        .coordinateSpace(name: DustSpace.wall)
        // Tiles that leave close their gaps over 300 ms, and tiles that grow as
        // their measurements arrive push their neighbours along.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: layout)
        .gesture(broomGesture(layout: layout, models: models))
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .named(DustSpace.lens)).origin } action: {
            flights.wallOrigin = $0
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Apps")
    }

    private func tileView(_ model: DustTileModel, frame: CGRect, palette: DustPalette,
                          layout: DustWallLayout) -> some View {
        DustTileView(model: model, selected: selectedIDs.contains(model.id), wallFocused: focused,
                     bounce: bounces[model.id], palette: palette, reduceMotion: reduceMotion,
                     hover: { inside in readout.hover(model.id, text: inside ? model.readout : nil) })
            .equatable()
            .frame(width: frame.width, height: frame.height)
            .contentShape(RoundedRectangle(cornerRadius: DustPainter.corner(frame.width), style: .continuous))
            .onTapGesture { click(model, layout: layout) }
            .contextMenu {
                Button(model.inPan ? "Remove from Pan" : "Add to Pan") { toggle(model, layout: layout) }
                    .disabled(model.isProtected)
                Divider()
                menu(model.id)
            }
            .accessibilityAction { actions.select(model.id) }
            .accessibilityActions {
                // An app that is part of macOS never goes in, so it isn't offered.
                if !model.isProtected {
                    Button(model.inPan ? "Remove from Pan" : "Add to Pan") { toggle(model, layout: layout) }
                }
            }
            .id(model.id)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.4)))
    }

    // MARK: Pointer and keyboard

    private func click(_ model: DustTileModel, layout: DustWallLayout) {
        focused = true
        if Self.modifiers().contains(.command) {
            toggle(model, layout: layout)
        } else {
            actions.select(model.id)
        }
    }

    private func handleKey(_ key: KeyEquivalent, layout: DustWallLayout, models: [String: DustTileModel],
                           scroller: ScrollViewProxy) -> KeyPress.Result {
        let current = layout.tiles.first { selectedIDs.contains($0.id) }?.id
        if key == .space {
            guard let current, let model = models[current] else { return .ignored }
            toggle(model, layout: layout)
            return .handled
        }
        let move: DustWallLayout.Move = if key == .leftArrow {
            .left
        } else if key == .rightArrow {
            .right
        } else if key == .upArrow {
            .up
        } else {
            .down
        }
        guard let target = layout.neighbor(of: current, move) else { return .handled }
        actions.select(target)
        if reduceMotion {
            scroller.scrollTo(target)
        } else {
            withAnimation(.easeOut(duration: 0.18)) { scroller.scrollTo(target) }
        }
        return .handled
    }

    private func toggle(_ model: DustTileModel, layout: DustWallLayout) {
        if model.inPan {
            // The pan can't change while a removal is under way; stay quiet then.
            guard !actions.setInPan(model.id, false) else { return }
            SoundBoard.shared.play(.tick, volume: 0.5)
        } else {
            collect(model, layout: layout)
        }
    }

    /// Into the pan: the tile's icon flies down and clicks as it lands. Returns
    /// whether the app went in, so nothing plays or puffs when it didn't.
    @discardableResult
    private func collect(_ model: DustTileModel, layout: DustWallLayout) -> Bool {
        guard !model.isProtected else {
            refuse(model)
            return false
        }
        guard actions.setInPan(model.id, true) else { return false }
        guard !reduceMotion, let frame = layout.frame(of: model.id) else {
            SoundBoard.shared.play(.land(model.sizeBucket), volume: 0.85)
            return true
        }
        let landed = pan.items.filter { !flights.flying.contains($0.id) }.count
        flights.launch(id: model.id, url: model.url, from: frame, slot: landed + flights.flying.count,
                       bucket: model.sizeBucket, now: ProcessInfo.processInfo.systemUptime)
        return true
    }

    private func refuse(_ model: DustTileModel) {
        bounce(model.id, .refuse)
        SoundBoard.shared.play(.thud, volume: 0.35)
        // A stroke across several macOS apps explains the first one only, as
        // resistance does, so VoiceOver isn't handed one announcement per tile.
        if broom.isSweeping {
            guard !broom.explainedRefusal else { return }
            broom.explainedRefusal = true
        }
        readout.show("\(model.name) is part of macOS and stays.")
    }

    private func bounce(_ id: String, _ kind: TileBounce.Kind) {
        guard !reduceMotion else { return }
        let direction = kind == .refuse ? CGVector(dx: 1, dy: 0) : broom.direction
        let amount: CGFloat = kind == .refuse ? 5 : 4
        bounces[id] = TileBounce(count: (bounces[id]?.count ?? 0) + 1, kind: kind,
                                 dx: direction.dx * amount, dy: direction.dy * amount)
    }

    // MARK: Broom

    private func broomGesture(layout: DustWallLayout, models: [String: DustTileModel]) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(DustSpace.wall))
            .onChanged { value in
                let now = ProcessInfo.processInfo.systemUptime
                if !broom.isSweeping {
                    guard !broom.declined else { return }
                    guard Self.modifiers().contains(.option) else {
                        // A click with a little trackpad drift isn't a drag worth explaining.
                        guard hypot(value.translation.width, value.translation.height) >= Self.hintDistance else { return }
                        broom.declined = true
                        readout.show("Hold ⌥ Option while you drag to sweep dusty apps into the pan.")
                        return
                    }
                    focused = true
                    broom.begin(at: value.startLocation, now: now)
                    SoundBoard.shared.warmUp()
                    SoundBoard.shared.play(.sweep, volume: 0.55)
                }
                let reached = broom.advance(to: value.location, layout: layout, now: now,
                                            kind: { models[$0]?.kind ?? .clean },
                                            inPan: { models[$0]?.inPan ?? false })
                for item in reached {
                    guard let model = models[item.id] else { continue }
                    sweep(model, outcome: item.outcome, layout: layout, now: now)
                }
            }
            .onEnded { _ in broom.end() }
    }

    private func sweep(_ model: DustTileModel, outcome: DustSweep.Outcome, layout: DustWallLayout, now: Double) {
        switch outcome {
        case .collected:
            guard collect(model, layout: layout), let frame = layout.frame(of: model.id) else { return }
            broom.puff(at: CGPoint(x: frame.midX, y: frame.midY), size: frame.width, now: now, reduceMotion: reduceMotion)
        case .resisted:
            bounce(model.id, .resist)
            SoundBoard.shared.play(.nudge, volume: 0.7)
            if !broom.explainedResistance {
                broom.explainedResistance = true
                readout.show(DustSweep.resistanceNote(name: model.name, level: model.dust, isRunning: model.isRunning))
            }
        case .refused:
            refuse(model)
        case .alreadyInPan:
            break
        }
    }

    /// How far a drag without Option travels before the wall explains the broom.
    private static var hintDistance: CGFloat { 12 }

    /// The modifier keys of the event being handled, or the keyboard's state.
    static func modifiers() -> NSEvent.ModifierFlags {
        NSEvent.modifierFlags.union(NSApp.currentEvent?.modifierFlags ?? [])
    }
}

/// Puts each tile at the frame `DustWallLayout` gave it. Unlike `.position`, a
/// tile keeps its own bounds, so scrolling to the selection reaches the tile and a
/// leaving tile shrinks around its own centre rather than the wall's.
private struct TilePlacement: Layout {
    let size: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let frame = subview[TileFrame.self]
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct TileFrame: LayoutValueKey {
    static let defaultValue = CGRect.zero
}

// MARK: - Tile

struct TileBounce: Equatable {
    enum Kind { case resist, refuse }

    let count: Int
    let kind: Kind
    let dx: CGFloat
    let dy: CGFloat
}

struct DustTrailPoint: Equatable {
    let point: CGPoint
    let time: Double
    /// The pointer re-entered here, so no streak joins it to the point before.
    let startsSegment: Bool
}

struct DustShakeOff: Equatable {
    static let duration = 1.0

    let start: Double
    let level: Double
}

/// One app on the wall: its icon on a plate, under as much dust as its
/// last-opened date earns.
struct DustTileView: View, Equatable {
    let model: DustTileModel
    let selected: Bool
    let wallFocused: Bool
    let bounce: TileBounce?
    let palette: DustPalette
    let reduceMotion: Bool
    let hover: (Bool) -> Void

    @State private var trail: [DustTrailPoint] = []
    @State private var trailVersion = 0
    @State private var hovering = false
    @State private var shakeOff: DustShakeOff?

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.model == right.model && left.selected == right.selected && left.wallFocused == right.wallFocused
            && left.bounce == right.bounce && left.palette == right.palette && left.reduceMotion == right.reduceMotion
    }

    var body: some View {
        let image = IconCache.icon(for: model.url, points: 128)
        let animating = !trail.isEmpty || shakeOff != nil
        TimelineView(.animation(minimumInterval: nil, paused: !animating)) { timeline in
            let frame = timeline.date
            let now = ProcessInfo.processInfo.systemUptime
            plate(image: image, now: now, frame: frame)
                .offset(x: shakeOffset(now))
        }
        .frame(width: model.side, height: model.side)
        .overlay { selectionRing }
        .modifier(BounceEffect(bounce: reduceMotion ? nil : bounce))
        .onContinuousHover(coordinateSpace: .local) { phase in track(phase) }
        .onChange(of: model.dust) { old, new in
            // A launch wipes the dust: the tile shakes it off.
            guard let old, old > 0.05, new == 0, !reduceMotion else { return }
            shakeOff = DustShakeOff(start: ProcessInfo.processInfo.systemUptime, level: old)
            SoundBoard.shared.play(.shakeOff, volume: 0.7)
        }
        .task(id: trailVersion) {
            guard !trail.isEmpty else { return }
            try? await Task.sleep(for: .seconds(DustPainter.settle + 0.05))
            guard !Task.isCancelled else { return }
            trail.removeAll()
        }
        .task(id: shakeOff?.start) {
            guard shakeOff != nil else { return }
            try? await Task.sleep(for: .seconds(DustShakeOff.duration))
            guard !Task.isCancelled else { return }
            shakeOff = nil
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.name)
        .accessibilityValue(model.accessibilityValue)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
    }

    private func plate(image: NSImage, now: Double, frame: Date) -> some View {
        let side = model.side
        let level = model.dust ?? 0
        let seed = RootBedLayout.stableHash(model.id)
        return ZStack(alignment: .top) {
            Canvas { context, _ in
                _ = frame
                DustPainter.paint(&context, side: side, icon: Image(nsImage: image), level: level, seed: seed,
                                  trail: trail, now: now, palette: palette, shakeOff: shakeOff)
            }
            .frame(width: side, height: side + DustPainter.overflow)
        }
        .frame(width: side, height: side, alignment: .top)
        .overlay(alignment: .bottom) { labels(level: level) }
        .overlay(alignment: .topTrailing) { panBadge }
        .overlay(alignment: .topLeading) { statusMark }
    }

    @ViewBuilder
    private func labels(level: Double) -> some View {
        let side = model.side
        if side >= 76 {
            VStack(spacing: 1) {
                Text(model.name)
                    .font(.system(size: side >= 124 ? 12 : 10.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if side >= 124 {
                    Text(model.size)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, side >= 124 ? 9 : 6)
            .opacity(1 - 0.15 * level)
        }
    }

    private var badgeSize: CGFloat { min(17, max(11, model.side * 0.2)) }

    @ViewBuilder
    private var panBadge: some View {
        if model.inPan {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.accentColor)
                .font(.system(size: badgeSize, weight: .semibold))
                .padding(3)
        }
    }

    @ViewBuilder
    private var statusMark: some View {
        Group {
            if model.isRunning {
                Circle().fill(.green).frame(width: 7, height: 7).padding(2)
            } else if model.isProtected {
                Image(systemName: "lock.fill").font(.system(size: badgeSize * 0.7)).foregroundStyle(.secondary)
            } else if model.dust == nil {
                // No known date: a faint question, never invented dust.
                Text("?").font(.system(size: badgeSize * 0.9, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary).opacity(0.55)
            }
        }
        .padding(model.side >= 76 ? 6 : 3)
    }

    @ViewBuilder
    private var selectionRing: some View {
        if selected {
            RoundedRectangle(cornerRadius: DustPainter.corner(model.side) + 3, style: .continuous)
                .strokeBorder(wallFocused ? Color.accentColor : Color.secondary.opacity(0.7), lineWidth: 2.5)
                .padding(-4)
        }
    }

    private func track(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            let entering = !hovering
            if entering {
                hovering = true
                hover(true)
            }
            guard !reduceMotion, (model.dust ?? 0) > 0 else { return }
            if !entering, let last = trail.last, hypot(last.point.x - point.x, last.point.y - point.y) < 2.5 { return }
            trail.append(DustTrailPoint(point: point, time: ProcessInfo.processInfo.systemUptime, startsSegment: entering))
            if trail.count > 160 { trail.removeFirst(trail.count - 160) }
            trailVersion &+= 1
        case .ended:
            hovering = false
            hover(false)
        }
    }

    private func shakeOffset(_ now: Double) -> CGFloat {
        guard let shakeOff else { return 0 }
        let t = now - shakeOff.start
        guard t > 0, t < 0.6 else { return 0 }
        return CGFloat(4.5 * sin(t * 2 * .pi * 12) * exp(-t * 5))
    }
}

/// A clean tile giving way a little under the broom and springing back; a
/// protected one shuddering.
private struct BounceEffect: ViewModifier {
    let bounce: TileBounce?

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: CGFloat(0), trigger: bounce?.count ?? 0) { view, amount in
            view.offset(x: (bounce?.dx ?? 0) * amount, y: (bounce?.dy ?? 0) * amount)
        } keyframes: { _ in
            KeyframeTrack(\.self) {
                CubicKeyframe(1, duration: 0.06)
                CubicKeyframe(bounce?.kind == .refuse ? -0.8 : 0.25, duration: 0.09)
                SpringKeyframe(0, duration: 0.32, spring: Spring(response: 0.28, dampingRatio: 0.4))
            }
        }
    }
}

// MARK: - Drawing

/// Draws a tile: plate, icon, the drained color and the dust over it.
enum DustPainter {
    /// Room under a tile for dust shaken off it.
    static let overflow: CGFloat = 26
    /// How long a streak takes to settle back.
    static let settle: Double = 2

    static func corner(_ side: CGFloat) -> CGFloat { min(14, side * 0.18) }

    static func iconRect(side: CGFloat) -> CGRect {
        let size = side >= 124 ? side * 0.46 : side >= 76 ? side * 0.52 : side * 0.72
        let top = side >= 76 ? side * 0.12 : (side - size) / 2
        return CGRect(x: (side - size) / 2, y: top, width: size, height: size)
    }

    static func paint(_ context: inout GraphicsContext, side: CGFloat, icon: Image, level: Double, seed: UInt64,
                      trail: [DustTrailPoint], now: Double, palette: DustPalette, shakeOff: DustShakeOff?) {
        let plate = Path(roundedRect: CGRect(x: 0, y: 0, width: side, height: side), cornerRadius: corner(side),
                         style: .continuous)
        context.fill(plate, with: .color(palette.plate.color))
        context.stroke(plate, with: .color(palette.plateEdge.color), lineWidth: palette.highContrast ? 1 : 0.5)

        // While dust is being shaken off, the film and the drained color fade
        // over 0.45 s and the specks fall away instead of sitting still.
        let fallTime = shakeOff.map { now - $0.start }
        let film = shakeOff.map { $0.level * max(0, 1 - (now - $0.start) / 0.45) } ?? level
        let width = max(10, min(18, side * 0.2))
        let streaking = trail.contains { now - $0.time < settle }

        let iconRect = iconRect(side: side)
        let drain = min(0.85, film * 0.85)
        if drain > 0.01 {
            var faded = context
            faded.addFilter(.saturation(1 - drain))
            faded.opacity = 1 - 0.2 * film
            faded.draw(icon, in: iconRect)
            // The streak shows the app's true colors.
            if streaking {
                context.drawLayer { layer in
                    layer.draw(icon, in: iconRect)
                    layer.blendMode = .destinationIn
                    strokeTrail(&layer, trail, now: now, width: width)
                }
            }
        } else {
            context.draw(icon, in: iconRect)
        }

        if film > 0.005 || (level > 0.005 && fallTime == nil) {
            context.drawLayer { layer in
                layer.clip(to: plate)
                layer.fill(plate, with: .color(palette.film.withAlpha(palette.filmStrength * film).color))
                if fallTime == nil {
                    var noise = DustNoise(seed: seed)
                    drawSpecks(&layer, side: side, level: level, noise: &noise, palette: palette, fallTime: nil)
                }
                if streaking {
                    layer.blendMode = .destinationOut
                    strokeTrail(&layer, trail, now: now, width: width)
                }
            }
        }
        if let shakeOff, let fallTime {
            var noise = DustNoise(seed: seed)
            drawSpecks(&context, side: side, level: shakeOff.level, noise: &noise, palette: palette, fallTime: fallTime)
        }
    }

    /// The pointer's path through the dust: clear for a third of a second, then
    /// settling back until it is gone at two seconds.
    static func strokeTrail(_ context: inout GraphicsContext, _ trail: [DustTrailPoint], now: Double, width: CGFloat) {
        for index in trail.indices {
            let point = trail[index]
            let age = now - point.time
            guard age < settle else { continue }
            let progress = max(0, min(1, (age - 0.35) / (settle - 0.35)))
            let strength = 1 - progress * progress * (3 - 2 * progress)
            var path = Path()
            path.move(to: index > 0 && !point.startsSegment ? trail[index - 1].point : point.point)
            path.addLine(to: point.point)
            context.stroke(path, with: .color(.white.opacity(strength)),
                           style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
        }
    }

    /// Grains and lint, settled thicker toward the top. The same seed always
    /// gives the same dust, and more dust only adds grains to it.
    static func drawSpecks(_ context: inout GraphicsContext, side: CGFloat, level: Double, noise: inout DustNoise,
                           palette: DustPalette, fallTime: Double?) {
        let strength = min(1, level * 1.5)
        func fall(_ point: CGPoint, delay: Double) -> (CGPoint, Double) {
            guard let fallTime else { return (point, 1) }
            let t = max(0, fallTime - delay)
            let moved = CGPoint(x: point.x + (point.x / side - 0.5) * 16 * t, y: point.y + 30 * t + 450 * t * t)
            return (moved, max(0, 1 - t / 0.55))
        }

        let grains = Int(level * Double(side * side) / 48)
        for _ in 0..<grains {
            let resting = CGPoint(x: noise.unit() * side, y: side * pow(noise.unit(), 1.3))
            let radius = 0.3 + noise.unit() * 0.75
            let light = noise.unit() < 0.64
            let alpha = (0.3 + Double(noise.unit()) * 0.55) * strength
            let (point, fade) = fall(resting, delay: Double(noise.unit()) * 0.18)
            guard alpha * fade > 0.01 else { continue }
            let rect = CGRect(x: point.x - radius, y: point.y - radius * 0.85, width: radius * 2, height: radius * 1.7)
            context.fill(Path(ellipseIn: rect), with: .color((light ? palette.lint : palette.grime).withAlpha(alpha * fade).color))
        }

        let fibers = Int(level * Double(side) / 10)
        for _ in 0..<fibers {
            let resting = CGPoint(x: noise.unit() * side, y: side * pow(noise.unit(), 1.2))
            let angle = noise.unit() * 2 * .pi
            let length = 3 + noise.unit() * 6
            let bend = (noise.unit() - 0.5) * 4
            let (start, fade) = fall(resting, delay: Double(noise.unit()) * 0.18)
            guard fade > 0.01 else { continue }
            let end = CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
            let control = CGPoint(x: (start.x + end.x) / 2 - sin(angle) * bend, y: (start.y + end.y) / 2 + cos(angle) * bend)
            var path = Path()
            path.move(to: start)
            path.addQuadCurve(to: end, control: control)
            context.stroke(path, with: .color(palette.lint.withAlpha(0.6 * strength * fade).color), lineWidth: 0.5)
        }
    }
}

/// SplitMix64: a small, deterministic noise source, so a tile's dust is the
/// same on every launch.
struct DustNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func unit() -> CGFloat {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return CGFloat(z >> 11) / CGFloat(UInt64(1) << 53)
    }
}

/// The wall's materials. Dust is a warm grey film with lighter lint and darker
/// grit, so it reads as texture as well as tone: the difference between a clean
/// and a dusty tile never depends on color alone.
struct DustPalette: Equatable {
    let plate: RGBA
    let plateEdge: RGBA
    let film: RGBA
    let filmStrength: Double
    let lint: RGBA
    let grime: RGBA
    let bristle: RGBA
    let tray: RGBA
    let trayEdge: RGBA
    let highContrast: Bool

    init(_ scheme: ColorScheme, contrast: ColorSchemeContrast) {
        highContrast = contrast == .increased
        if scheme == .dark {
            plate = RGBA(0x2B2A28)
            plateEdge = RGBA(0xFFFFFF, alpha: highContrast ? 0.45 : 0.1)
            film = RGBA(0x8E877B)
            filmStrength = highContrast ? 0.34 : 0.5
            lint = RGBA(0xDDD5C6)
            grime = RGBA(0x57524A)
            bristle = RGBA(0xCFC6B6)
            tray = RGBA(0x3A3936)
            trayEdge = RGBA(0x9A958E)
        } else {
            plate = RGBA(0xFCFBF9)
            plateEdge = RGBA(0x000000, alpha: highContrast ? 0.5 : 0.12)
            film = RGBA(0xC9BEAC)
            filmStrength = highContrast ? 0.4 : 0.58
            lint = RGBA(0xF4EFE6)
            grime = RGBA(0x8A7F70)
            bristle = RGBA(0x6E6456)
            tray = RGBA(0xE9E6E1)
            trayEdge = RGBA(0x8F8A82)
        }
    }
}

// MARK: - Broom

/// The broom stroke and the dust it raises. Drawn by a timeline that runs only
/// while something is moving; nothing here is observed except whether it is.
@MainActor @Observable
final class BroomBoard {
    private(set) var isActive = false

    @ObservationIgnored private(set) var isSweeping = false
    /// The drag started without Option: it isn't a sweep, and says so once.
    @ObservationIgnored var declined = false
    @ObservationIgnored var explainedResistance = false
    @ObservationIgnored var explainedRefusal = false
    @ObservationIgnored private(set) var direction = CGVector(dx: 1, dy: 0)
    @ObservationIgnored private var sweep = DustSweep()
    @ObservationIgnored private var collected: Set<String> = []
    @ObservationIgnored private var strokes: [[DustTrailPoint]] = []
    @ObservationIgnored private var puffs: [DustPuff] = []
    @ObservationIgnored private var lastSwish: Double = 0
    @ObservationIgnored private var settleRequested = false

    static let fade: Double = 0.7
    static let radius: CGFloat = 10

    func begin(at point: CGPoint, now: Double) {
        isSweeping = true
        explainedResistance = false
        explainedRefusal = false
        collected = []
        strokes.append([DustTrailPoint(point: point, time: now, startsSegment: true)])
        lastSwish = now
        wake()
    }

    func advance(to point: CGPoint, layout: DustWallLayout, now: Double, kind: (String) -> DustSweep.Kind,
                 inPan: (String) -> Bool) -> [DustSweep.Reached] {
        guard isSweeping, let last = strokes.last?.last else { return [] }
        let dx = point.x - last.point.x
        let dy = point.y - last.point.y
        let length = hypot(dx, dy)
        if length > 0.5 { direction = CGVector(dx: dx / length, dy: dy / length) }
        strokes[strokes.count - 1].append(DustTrailPoint(point: point, time: now, startsSegment: false))
        if now - lastSwish > 0.45, length / max(now - last.time, 1.0 / 120) > 250 {
            SoundBoard.shared.play(.sweep, volume: 0.4)
            lastSwish = now
        }
        let touched = layout.tilesSwept(from: last.point, to: point, radius: Self.radius)
        let collected = collected
        let reached = sweep.advance(touched: touched, kind: kind, inPan: { inPan($0) || collected.contains($0) }, now: now)
        for item in reached where item.outcome == .collected { self.collected.insert(item.id) }
        wake()
        return reached
    }

    func end() {
        isSweeping = false
        declined = false
        sweep.lift()
        wake()
    }

    /// Dust thrown up where a tile left the wall.
    func puff(at point: CGPoint, size: CGFloat, now: Double, reduceMotion: Bool) {
        guard !reduceMotion else { return }
        var noise = DustNoise(seed: UInt64(abs(Int(point.x * 31 + point.y * 17))) &+ UInt64(puffs.count))
        for _ in 0..<10 {
            let angle = -Double.pi / 2 + (Double(noise.unit()) - 0.5) * 2.4
            let speed = 20 + Double(noise.unit()) * 50
            let start = CGPoint(x: point.x + (noise.unit() - 0.5) * size * 0.6, y: point.y + (noise.unit() - 0.5) * size * 0.4)
            puffs.append(DustPuff(position: start, velocity: CGVector(dx: cos(angle) * speed, dy: sin(angle) * speed),
                                  radius: 1 + noise.unit() * 2.2, life: 0.5 + Double(noise.unit()) * 0.4, born: now))
        }
        wake()
    }

    func render(into context: inout GraphicsContext, palette: DustPalette, now: Double) {
        // Drop what has faded: whole strokes, and the faded head of a long one.
        let current = isSweeping ? strokes.count - 1 : -1
        strokes = strokes.enumerated().compactMap { index, stroke in
            guard index == current || stroke.last.map({ now - $0.time <= Self.fade }) == true else { return nil }
            let firstLive = stroke.firstIndex { now - $0.time <= Self.fade } ?? stroke.count - 1
            return Array(stroke[max(0, firstLive - 1)...])
        }

        for stroke in strokes {
            for index in stroke.indices.dropFirst() {
                let from = stroke[index - 1].point
                let to = stroke[index].point
                let age = now - stroke[index].time
                guard age < Self.fade else { continue }
                let dx = to.x - from.x
                let dy = to.y - from.y
                let length = max(hypot(dx, dy), 0.001)
                let normal = CGVector(dx: -dy / length, dy: dx / length)
                let alpha = 0.3 * (1 - age / Self.fade)
                // A soft band where the head passed, and the bristles' tracks in it.
                var band = Path()
                band.move(to: from)
                band.addLine(to: to)
                context.stroke(band, with: .color(palette.bristle.withAlpha(alpha * 0.25).color),
                               style: StrokeStyle(lineWidth: Self.radius * 2, lineCap: .round))
                for offset in [-8.0, -4.5, -1.0, 2.5, 6.0, 9.0] as [CGFloat] {
                    var bristle = Path()
                    bristle.move(to: CGPoint(x: from.x + normal.dx * offset, y: from.y + normal.dy * offset))
                    bristle.addLine(to: CGPoint(x: to.x + normal.dx * offset, y: to.y + normal.dy * offset))
                    context.stroke(bristle, with: .color(palette.bristle.withAlpha(alpha).color), lineWidth: 0.8)
                }
            }
        }

        puffs.removeAll { now - $0.born > $0.life }
        for puff in puffs {
            let age = now - puff.born
            let drag = 1 - min(age / puff.life, 1) * 0.6
            let position = CGPoint(x: puff.position.x + puff.velocity.dx * age * drag,
                                   y: puff.position.y + puff.velocity.dy * age * drag)
            let fade = 1 - age / puff.life
            let radius = puff.radius * (1 + age * 1.5)
            context.fill(Path(ellipseIn: CGRect(x: position.x - radius, y: position.y - radius, width: radius * 2, height: radius * 2)),
                         with: .color(palette.film.withAlpha(0.55 * fade).color))
        }

        if !isSweeping, strokes.isEmpty, puffs.isEmpty, isActive, !settleRequested {
            settleRequested = true
            Task { [weak self] in
                guard let self else { return }
                self.settleRequested = false
                if !self.isSweeping, self.strokes.isEmpty, self.puffs.isEmpty { self.isActive = false }
            }
        }
    }

    private func wake() {
        if !isActive { isActive = true }
    }
}

private struct DustPuff {
    let position: CGPoint
    let velocity: CGVector
    let radius: CGFloat
    let life: Double
    let born: Double
}

private struct BroomLayer: View {
    let broom: BroomBoard
    let palette: DustPalette

    var body: some View {
        let active = broom.isActive
        TimelineView(.animation(minimumInterval: nil, paused: !active)) { timeline in
            let frame = timeline.date
            Canvas { context, _ in
                _ = frame
                broom.render(into: &context, palette: palette, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Flights

/// Icons on their way from the wall into the pan.
@MainActor @Observable
final class FlightBoard {
    private(set) var flying: Set<String> = []
    private(set) var landCount = 0
    /// The wall's content origin and the pan's pile, in the lens's coordinates.
    @ObservationIgnored var wallOrigin: CGPoint = .zero
    @ObservationIgnored var pile: CGRect = .zero
    @ObservationIgnored private var flights: [Flight] = []

    static let duration = 0.34

    private struct Flight {
        let id: String
        let icon: NSImage
        let from: CGRect
        let slot: Int
        let bucket: Int
        let start: Double
    }

    func launch(id: String, url: URL, from frame: CGRect, slot: Int, bucket: Int, now: Double) {
        guard !flying.contains(id) else { return }
        flights.append(Flight(id: id, icon: IconCache.icon(for: url, points: 128),
                              from: frame.offsetBy(dx: wallOrigin.x, dy: wallOrigin.y),
                              slot: slot, bucket: bucket, start: now))
        flying.insert(id)
    }

    func render(into context: inout GraphicsContext, now: Double) {
        var landed: [Flight] = []
        for flight in flights {
            let t = (now - flight.start) / Self.duration
            if t >= 1 {
                landed.append(flight)
                continue
            }
            let eased = CGFloat(t * t * (3 - 2 * t))
            let start = CGPoint(x: flight.from.midX, y: flight.from.midY)
            let end = slotCenter(flight.slot)
            let control = CGPoint(x: (start.x + end.x) / 2, y: min(start.y, end.y) - 40)
            let u = 1 - eased
            let point = CGPoint(x: u * u * start.x + 2 * u * eased * control.x + eased * eased * end.x,
                                y: u * u * start.y + 2 * u * eased * control.y + eased * eased * end.y)
            let startSize = min(DustPainter.iconRect(side: flight.from.width).width, 96)
            let size = startSize + (DustPan.iconSize - startSize) * eased
            var drawing = context
            drawing.translateBy(x: point.x, y: point.y)
            drawing.rotate(by: .radians(Double(sin(eased * .pi)) * 0.25))
            drawing.addFilter(.shadow(color: .black.opacity(0.25), radius: 4, y: 2))
            drawing.draw(Image(nsImage: flight.icon), in: CGRect(x: -size / 2, y: -size / 2, width: size, height: size))
        }
        guard !landed.isEmpty else { return }
        let ids = Set(landed.map(\.id))
        flights.removeAll { ids.contains($0.id) }
        Task { [weak self] in self?.land(landed) }
    }

    private func land(_ landed: [Flight]) {
        for flight in landed {
            flying.remove(flight.id)
            SoundBoard.shared.play(.land(flight.bucket), volume: 0.85)
        }
        landCount &+= 1
    }

    private func slotCenter(_ index: Int) -> CGPoint {
        CGPoint(x: pile.minX + DustPan.pileInset + CGFloat(min(index, DustPan.maxVisible - 1)) * DustPan.step
                    + DustPan.iconSize / 2,
                y: pile.minY + DustPan.iconTop + DustPan.iconSize / 2)
    }
}

private struct FlightLayer: View {
    let flights: FlightBoard

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: flights.flying.isEmpty)) { timeline in
            let frame = timeline.date
            Canvas { context, _ in
                _ = frame
                flights.render(into: &context, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Pan

/// The dustpan under the wall. What's in it is the batch selection: the same
/// set as the list's checkboxes, reviewed in the same sheet.
struct DustPan: View {
    static let iconSize: CGFloat = 24
    static let step: CGFloat = 13
    static let maxVisible = 7
    static let pileInset: CGFloat = 10
    static let iconTop: CGFloat = 5
    static var pileWidth: CGFloat { pileInset * 2 + iconSize + step * CGFloat(maxVisible - 1) }

    let summary: DustPanSummary
    let hidden: Set<String>
    let landCount: Int
    let palette: DustPalette
    let reduceMotion: Bool
    let review: () -> Void
    let empty: () -> Void
    let reportPile: (CGRect) -> Void

    var body: some View {
        let shown = summary.items.filter { !hidden.contains($0.id) }
        let tipping = !summary.tipping.isEmpty
        HStack(spacing: 12) {
            pile(shown, tipping: tipping)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(DustSpace.lens)) } action: { reportPile($0) }
            if summary.items.isEmpty {
                Text("Hold ⌥ and drag across dusty apps, or press Space, to put them in the pan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(summary.title)
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !summary.items.isEmpty {
                Button("Empty", action: empty)
                    .help("Take every app out of the pan")
                    .disabled(!summary.canEmpty)
                Button("Review…", action: review)
                    .buttonStyle(.borderedProminent)
                    .help("Review every path before anything moves to the Trash")
                    .disabled(!summary.canReview)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pan")
        .accessibilityValue(summary.items.isEmpty ? "Empty" : summary.title)
    }

    private func pile(_ shown: [DustPanItem], tipping: Bool) -> some View {
        let visible = Array(shown.suffix(Self.maxVisible))
        return ZStack(alignment: .topLeading) {
            PanShape(part: .back).fill(palette.tray.mixed(with: palette.trayEdge, 0.25).color)
            ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                let leaving = summary.tipping.contains(item.id)
                Image(nsImage: IconCache.icon(for: item.url))
                    .resizable()
                    .frame(width: Self.iconSize, height: Self.iconSize)
                    .offset(x: Self.pileInset + CGFloat(index) * Self.step + (leaving && !reduceMotion ? 70 : 0),
                            y: Self.iconTop + (leaving && !reduceMotion ? 10 : 0))
                    .opacity(leaving ? 0 : 1)
                    .animation(.easeIn(duration: 0.3).delay(leaving ? Double(index) * 0.035 : 0), value: leaving)
            }
            PanShape(part: .front).fill(palette.tray.color)
            PanShape(part: .front).stroke(palette.trayEdge.color, lineWidth: 1)
            if shown.count > Self.maxVisible {
                Text("+\(shown.count - Self.maxVisible)")
                    .font(.caption2.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: Self.pileWidth - 8, height: 14, alignment: .trailing)
                    .offset(y: 25)
            }
        }
        .frame(width: Self.pileWidth, height: 40, alignment: .topLeading)
        .rotationEffect(.degrees(tipping && !reduceMotion ? -9 : 0), anchor: .bottomTrailing)
        .animation(.easeInOut(duration: 0.25), value: tipping)
        .keyframeAnimator(initialValue: CGFloat(0), trigger: reduceMotion ? 0 : landCount) { view, y in
            view.offset(y: y)
        } keyframes: { _ in
            KeyframeTrack(\.self) {
                CubicKeyframe(2.5, duration: 0.05)
                SpringKeyframe(0, duration: 0.3, spring: Spring(response: 0.22, dampingRatio: 0.45))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A dustpan seen from the front: a back wall behind the pile, and a shallow
/// front lip with a short handle that hides the bottom of the icons.
private struct PanShape: Shape {
    enum Part { case back, front }

    let part: Part

    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch part {
        case .back:
            path.addRoundedRect(in: CGRect(x: 4, y: 18, width: rect.width - 8, height: 10),
                                cornerSize: CGSize(width: 3, height: 3))
        case .front:
            path.move(to: CGPoint(x: 0, y: 25))
            path.addLine(to: CGPoint(x: rect.width - 4, y: 25))
            path.addLine(to: CGPoint(x: rect.width - 9, y: rect.height - 2))
            path.addQuadCurve(to: CGPoint(x: rect.width - 13, y: rect.height),
                              control: CGPoint(x: rect.width - 10, y: rect.height))
            path.addLine(to: CGPoint(x: 9, y: rect.height))
            path.addQuadCurve(to: CGPoint(x: 5, y: rect.height - 2), control: CGPoint(x: 6, y: rect.height))
            path.closeSubpath()
            path.addRoundedRect(in: CGRect(x: rect.width - 6, y: 12, width: 5, height: 14),
                                cornerSize: CGSize(width: 2, height: 2))
        }
        return path
    }
}

// MARK: - Readout

/// The line under the wall: what the pointer is over, or a short explanation.
/// Kept in its own observable so hovering redraws only this line, never the wall.
@MainActor @Observable
final class DustReadout {
    private(set) var hovered: String?
    private(set) var message: String?
    @ObservationIgnored private var hoveredID: String?
    @ObservationIgnored private var clearMessage: Task<Void, Never>?

    var line: String? { message ?? hovered }

    func hover(_ id: String, text: String?) {
        if let text {
            hoveredID = id
            hovered = text
        } else if hoveredID == id {
            hoveredID = nil
            hovered = nil
        }
    }

    /// A short explanation, also spoken by VoiceOver, since it answers something
    /// you just did. Hover readouts are not announced.
    func show(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
        message = text
        clearMessage?.cancel()
        clearMessage = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }

    func reset() {
        hoveredID = nil
        hovered = nil
        message = nil
        clearMessage?.cancel()
    }
}

struct DustReadoutLine: View {
    let readout: DustReadout

    var body: some View {
        if let line = readout.line {
            Text(line)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

// MARK: - Commands

/// View → as List (⌘1) and as Forgotten Wall (⌘2).
struct LensCommands: Commands {
    @AppStorage(AppLens.preferenceKey) private var lens: AppLens = .list

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            ForEach(AppLens.allCases) { option in
                Toggle(option.menuTitle, isOn: Binding(get: { lens == option }, set: { if $0 { lens = option } }))
                    .keyboardShortcut(option == .list ? "1" : "2", modifiers: .command)
            }
            Divider()
        }
    }
}
