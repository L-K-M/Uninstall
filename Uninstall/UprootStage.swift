import AppKit
import SwiftUI

/// What the bed shows while an app is on its way to the Trash and after it has gone.
struct DepartedSubject {
    let subject: RootBedSubject
    let icon: NSImage
    /// The related items that left with the app. The rest stay drawn in the soil.
    let movedRootIDs: Set<String>
}

/// The model's answer when the bed asks to lift an app out for review.
enum UprootResponse {
    /// The removal plan exists; these related items are in it.
    case lifted(Set<String>)
    /// The app can't be reviewed right now, and why.
    case refused(String)
}

/// The Uproot bed's state machine and its small physics simulation.
///
/// Phases follow the removal model exactly: `lifted` exists only while the model
/// holds a pending plan for this app, `departing` only while that plan is being
/// carried out. Everything that moves (the icon, each root tip, the bin lid,
/// soil grains) is a damped spring or particle advanced by a `TimelineView` that
/// runs only while something is moving.
@MainActor @Observable
final class UprootStage {
    enum Phase: Equatable {
        case resting
        case straining
        case lifted
        case departing
        case swallowing
        case gone
    }

    private(set) var phase: Phase = .resting
    private(set) var subjectID: String?
    private(set) var departed: DepartedSubject?
    private(set) var isAnimating = false
    private(set) var isDragging = false
    /// A one-line explanation shown under the soil: why a pull was refused, or what to try.
    /// VoiceOver hears it too, since it answers something you just did.
    private(set) var message: String? {
        didSet {
            if let message, message != oldValue { AccessibilityNotification.Announcement(message).post() }
        }
    }
    var hoveredRootID: String?

    // MARK: Simulation (redrawn by the timeline, not observed)

    @ObservationIgnored private var motions: [String: RootMotion] = [:]
    @ObservationIgnored private var icon = DampedPoint(.zero)
    @ObservationIgnored private var iconScale = DampedValue(1)
    @ObservationIgnored private var iconAlpha = DampedValue(1)
    @ObservationIgnored private var lid = DampedValue(0)
    @ObservationIgnored private var binWobble = DampedValue(0)
    @ObservationIgnored private var particles: [Particle] = []
    @ObservationIgnored private var shakeStart: Double?
    @ObservationIgnored private var lastStep: Double = 0
    @ObservationIgnored private var outIDs: Set<String> = []
    @ObservationIgnored private var strain: Double = 0
    @ObservationIgnored private var dragTarget: CGPoint?
    @ObservationIgnored private var dragBase: CGPoint = .zero
    /// Where the icon would be if it tracked the pointer exactly, during a drag.
    @ObservationIgnored private var pointer: CGPoint = .zero
    @ObservationIgnored private var refusedThisDrag = false
    /// The drag that lifts an app can't also drop it in the bin: confirming always
    /// takes a second, deliberate act after the manifest has appeared.
    @ObservationIgnored private var liftedDuringDrag = false
    @ObservationIgnored private var liftedAt: Double = 0
    @ObservationIgnored private var layout: RootBedLayout?
    @ObservationIgnored private var reduceMotion = false
    @ObservationIgnored private var settleRequested = false
    @ObservationIgnored private var pebbles: (size: CGSize, items: [Pebble])?
    @ObservationIgnored private var placedIcon = false

    private static let carryLimit: CGFloat = 10
    /// Seconds the lifted icon bobs before it hangs still.
    private static let bobSettle: Double = 4

    private func clock() -> Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Lifecycle

    /// Shows a different app. Anything in flight for the previous one is dropped;
    /// the caller has already cancelled its plan.
    func present(_ id: String?) {
        guard id != subjectID || phase == .gone else { return }
        if isInFlight { return }
        subjectID = id
        resetSimulation()
        phase = .resting
        departed = nil
        message = nil
        hoveredRootID = nil
        wake()
    }

    private func resetSimulation() {
        // The bed can be swapped out mid-drag (a keyboard selection change), so the
        // gesture's end may never arrive.
        isDragging = false
        motions = [:]
        particles = []
        outIDs = []
        strain = 0
        dragTarget = nil
        shakeStart = nil
        placedIcon = false
        iconScale = DampedValue(1)
        iconAlpha = DampedValue(1)
        lid = DampedValue(0)
        binWobble = DampedValue(0)
    }

    /// The app is on its way into the bin and the removal may not have reported yet.
    var isInFlight: Bool { phase == .departing || phase == .swallowing }

    private func wake() {
        if !isAnimating { isAnimating = true }
    }

    // MARK: Gestures

    func tug() {
        guard phase == .resting, let layout else { return }
        icon.y.velocity -= reduceMotion ? 0 : 150
        spawnGrains(at: CGPoint(x: layout.restIconCenter.x, y: layout.groundY + 2), stratum: .regenerates, count: 6, spread: 0.6)
        SoundBoard.shared.play(.settle, volume: 0.6)
        message = "Drag the icon up to pull it out, or press ⌘⌫."
        wake()
    }

    func dragChanged(_ translation: CGSize, subject: RootBedSubject, uproot: () -> UprootResponse) {
        guard let layout, [.resting, .straining, .lifted].contains(phase) else { return }
        let now = clock()
        if !isDragging {
            isDragging = true
            refusedThisDrag = false
            liftedDuringDrag = false
            if phase == .resting {
                phase = .straining
                message = nil
                SoundBoard.shared.warmUp()
                SoundBoard.shared.play(.grip, volume: 0.7)
                dragBase = layout.restIconCenter
            } else {
                dragBase = icon.point
            }
        }
        pointer = CGPoint(x: dragBase.x + translation.width, y: dragBase.y + translation.height)
        wake()

        switch phase {
        case .straining:
            let pull = max(0, -translation.height)
            let rest = layout.restIconCenter
            if subject.lock == .protectedApp {
                // Set in concrete: it barely moves, then refuses.
                dragTarget = CGPoint(x: rest.x + translation.width * 0.03, y: rest.y - min(4, pull * 0.05))
                if pull > 34, !refusedThisDrag { refuse(RootLock.protectedApp.explanation) }
                return
            }
            let threshold = Self.uprootThreshold(subject)
            let progress = min(Double(pull / threshold), 1)
            strain = progress
            // The icon lags the pointer while the roots hold; heavier apps lag more.
            let slack = 0.46 - 0.16 * Self.weight(subject)
            dragTarget = CGPoint(x: rest.x + translation.width * 0.1,
                                 y: rest.y - threshold * slack * CGFloat(1 - pow(1 - progress, 2)))

            // Roots the user didn't choose snap loose one by one as the strain builds.
            let staying = subject.roots.filter { !$0.chosen }
                .sorted { (layout.tips[$0.id]?.popOrder ?? 0) < (layout.tips[$1.id]?.popOrder ?? 0) }
            for (index, root) in staying.enumerated() where progress >= 0.3 + 0.12 * Double(index) {
                if motions[root.id]?.attach.target == 1 { snip(root.id, at: now) }
            }

            guard pull >= threshold, !refusedThisDrag else { return }
            switch uproot() {
            case .lifted(let ids):
                give(ids, subject: subject, at: now, dragging: true)
            case .refused(let reason):
                refuse(reason)
            }

        case .lifted:
            let bounds = CGRect(origin: .zero, size: layout.size)
                .insetBy(dx: RootBedLayout.iconSize / 2, dy: RootBedLayout.iconSize / 2)
            let target = CGPoint(x: dragBase.x + translation.width, y: dragBase.y + translation.height)
            dragTarget = CGPoint(x: min(max(target.x, bounds.minX), bounds.maxX),
                                 y: min(max(target.y, bounds.minY), layout.groundY + Self.carryLimit))
            let distance = hypot(icon.point.x - layout.binMouth.x, icon.point.y - layout.binMouth.y)
            lid.target = !liftedDuringDrag && distance < 120 ? Double(1 - distance / 120) : 0

        default:
            break
        }
    }

    func dragEnded(subject: RootBedSubject, icon image: NSImage, confirm: () -> Bool, cancel: () -> Void) {
        guard isDragging, let layout else { return }
        isDragging = false
        dragTarget = nil
        wake()

        switch phase {
        case .straining:
            phase = .resting
            for id in motions.keys { motions[id]?.attach.target = 1 }
            if strain > 0.15 { SoundBoard.shared.play(.settle, volume: 0.7) }
            strain = 0

        case .lifted:
            switch Self.release(pointer: pointer, icon: icon.point, layout: layout, liftedDuringDrag: liftedDuringDrag) {
            case .depart:
                depart(subject: subject, icon: image, confirm: confirm)
            case .replant:
                cancel()
                replant()
            case .float:
                lid.target = 0
            }

        default:
            break
        }
    }

    /// What letting go of a lifted app does.
    enum Release: Equatable {
        /// Dropped into the bin: carry out the plan.
        case depart
        /// Carried back over its hole: put it back.
        case replant
        /// Anywhere else: it floats up and the manifest stays open.
        case float
    }

    /// Going back into the hole follows the pointer, not the icon. Just after the
    /// soil gives, the icon is still springing up from 22 to 24 pt, inside the
    /// 30 pt hole radius, so a quick flick released then would otherwise replant
    /// the app the user just pulled out. The bin needs the icon itself over its
    /// mouth, and never on the drag that lifted the app.
    static func release(pointer: CGPoint, icon: CGPoint, layout: RootBedLayout, liftedDuringDrag: Bool) -> Release {
        if !liftedDuringDrag, hypot(icon.x - layout.binMouth.x, icon.y - layout.binMouth.y) < 54 { return .depart }
        let rest = layout.restIconCenter
        if pointer.y > rest.y - 30, abs(pointer.x - rest.x) < 70 { return .replant }
        return .float
    }

    /// The keyboard and button path: the same pull, performed for you.
    func autoUproot(subject: RootBedSubject, uproot: () -> UprootResponse) {
        guard phase == .resting, layout != nil else { return }
        if subject.lock == .protectedApp {
            refuse(RootLock.protectedApp.explanation)
            return
        }
        switch uproot() {
        case .lifted(let ids):
            SoundBoard.shared.warmUp()
            SoundBoard.shared.play(.grip, volume: 0.6)
            give(ids, subject: subject, at: clock(), dragging: false)
        case .refused(let reason):
            refuse(reason)
        }
    }

    /// The plan changed while lifted (the user ticked a file in the manifest).
    func planChanged(_ ids: Set<String>) {
        guard phase == .lifted else { return }
        let now = clock()
        let added = ids.subtracting(outIDs).sorted { (layout?.tips[$0]?.popOrder ?? 0) < (layout?.tips[$1]?.popOrder ?? 0) }
        for (index, id) in added.enumerated() {
            motions[id]?.attach.target = 1
            motions[id]?.popAt = now + 0.02 + Double(index) * 0.05
            motions[id]?.popIndex = index
        }
        for id in outIDs.subtracting(ids) {
            sendHome(id)
            snip(id, at: now)
        }
        outIDs = ids
        spreadHangs(ids.sorted { (layout?.tips[$0]?.popOrder ?? 0) < (layout?.tips[$1]?.popOrder ?? 0) })
        wake()
    }

    /// Escape, "Keep", or a selection change: back into the ground.
    func replant() {
        guard phase == .lifted || phase == .straining else { return }
        phase = .resting
        outIDs = []
        for id in motions.keys {
            sendHome(id)
            motions[id]?.attach.target = 1
            motions[id]?.popAt = nil
            motions[id]?.snipAt = nil
        }
        lid.target = 0
        SoundBoard.shared.play(.settle)
        wake()
    }

    /// Return, the button, a click on the bin, or a drop on it.
    func depart(subject: RootBedSubject, icon image: NSImage, confirm: () -> Bool) {
        guard phase == .lifted else { return }
        departed = DepartedSubject(subject: subject, icon: image, movedRootIDs: outIDs)
        phase = .departing
        lid.target = 1
        message = nil
        wake()
        if !confirm() { spitBack() }
    }

    /// Called once the model reports the removal finished. `stillPresent` lists
    /// chosen items that are still at their original paths, so the aftermath shows
    /// them in the soil rather than claiming they left.
    func removalFinished(appRemoved: Bool, stillPresent: Set<String> = []) {
        guard phase == .departing else { return }
        wake()
        guard appRemoved else {
            spitBack()
            return
        }
        if let departed, !stillPresent.isEmpty {
            self.departed = DepartedSubject(subject: departed.subject, icon: departed.icon,
                                            movedRootIDs: departed.movedRootIDs.subtracting(stillPresent))
            // The roots are drawn from `outIDs` until the bed resets, so a file that
            // stayed must leave it too, or it keeps the solid "moves" look.
            outIDs.subtract(stillPresent)
            for id in stillPresent { sendHome(id) }
        }
        phase = .swallowing
        SoundBoard.shared.play(.swallow)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(210))
            guard let self, self.phase == .swallowing else { return }
            self.lid.target = 0
            self.binWobble.velocity += self.reduceMotion ? 0 : 9
            self.spawnGrains(at: self.layout?.binMouth ?? .zero, stratum: .regenerates, count: 5, spread: 0.5)
            self.wake()
            try? await Task.sleep(for: .milliseconds(420))
            guard self.phase == .swallowing else { return }
            self.phase = .gone
            self.wake()
        }
    }

    // MARK: Transitions

    private func give(_ ids: Set<String>, subject: RootBedSubject, at now: Double, dragging: Bool) {
        guard let layout else { return }
        phase = .lifted
        outIDs = ids
        strain = 0
        message = nil
        hoveredRootID = nil
        liftedDuringDrag = dragging
        liftedAt = now

        let staying = subject.roots.filter { !ids.contains($0.id) }
        for (index, root) in staying.enumerated() where motions[root.id]?.attach.target == 1 {
            snip(root.id, at: now + Double(index) * 0.025)
        }
        let leaving = subject.roots.filter { ids.contains($0.id) }
            .sorted { (layout.tips[$0.id]?.popOrder ?? 0) < (layout.tips[$1.id]?.popOrder ?? 0) }
        // The whole cascade fits a fixed budget, so fifteen roots don't take twice as long as five.
        spreadHangs(leaving.map(\.id))
        let start = dragging ? 0.02 : 0.05
        let interval = min(dragging ? 0.045 : 0.03, (dragging ? 0.4 : 0.16) / Double(max(leaving.count, 1)))
        for (index, root) in leaving.enumerated() {
            motions[root.id]?.popAt = now + start + Double(index) * interval
            motions[root.id]?.popIndex = index
        }
        if leaving.isEmpty { SoundBoard.shared.play(.pop(2), volume: 0.8) }
        if dragging { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
        spawnGrains(at: CGPoint(x: layout.restIconCenter.x, y: layout.groundY + 1), stratum: .regenerates,
                    count: 16, spread: 1)
        wake()
    }

    /// Fans the roots that come out evenly under the icon, shallowest on the left.
    private func spreadHangs(_ ids: [String]) {
        let count = ids.count
        let width = min(70, CGFloat(count) * 15)
        for (index, id) in ids.enumerated() {
            let offset = count > 1 ? (CGFloat(index) / CGFloat(count - 1) - 0.5) * width : 0
            motions[id]?.hang.dx = offset
        }
    }

    private func refuse(_ reason: String) {
        refusedThisDrag = true
        message = reason
        shakeStart = reduceMotion ? nil : clock()
        SoundBoard.shared.play(.thud)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        wake()
    }

    private func spitBack() {
        guard let layout else { return }
        phase = .resting
        departed = nil
        outIDs = []
        for id in motions.keys {
            sendHome(id)
            motions[id]?.attach.target = 1
            motions[id]?.popAt = nil
        }
        if !reduceMotion {
            icon.x.velocity -= 120
            icon.y.velocity -= 260
        }
        lid.target = 0
        shakeStart = reduceMotion ? nil : clock() + 0.25
        spawnGrains(at: layout.binMouth, stratum: .regenerates, count: 8, spread: 0.7)
        SoundBoard.shared.play(.thud)
        wake()
    }

    private func snip(_ id: String, at time: Double) {
        motions[id]?.snipAt = time
        motions[id]?.attach.target = 0
    }

    private func sendHome(_ id: String) {
        guard var motion = motions[id] else { return }
        motion.isOut = false
        motion.popAt = nil
        motion.outness.target = 0
        if let tip = layout?.tips[id]?.point { motion.tip.target = tip }
        motions[id] = motion
    }

    private func pop(_ id: String, now: Double) {
        guard var motion = motions[id], let tip = layout?.tips[id] else { return }
        motion.isOut = true
        motion.popAt = nil
        motion.poppedAt = now
        motion.attach.target = 1
        motion.attach.value = max(motion.attach.value, 0.6)
        motion.outness.target = 1
        if !reduceMotion {
            motion.tip.x.velocity += (motion.hang.dx >= 0 ? 1 : -1) * 70
            motion.tip.y.velocity -= 460
        }
        motions[id] = motion
        spawnGrains(at: tip.point, stratum: tip.stratum, count: 12, spread: 1)
        particles.append(Particle(kind: .puff, position: tip.point, velocity: .zero, life: 0.32, radius: 3, shade: 0, stratum: tip.stratum))
        // Later pops are quieter and the cascade stops sounding after eight, so a big app
        // reads as a rumble of roots rather than a slot machine.
        if motion.popIndex < 8 {
            SoundBoard.shared.play(.pop(Self.sizeBucket(motion.bytes)), volume: Float(max(0.35, pow(0.86, Double(motion.popIndex)))))
        }
        if isDragging { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) }
    }

    // MARK: Simulation

    /// Brings the simulation up to `now`, reconciling it with the subject first.
    private func advance(subject: RootBedSubject, layout: RootBedLayout, now: Double) {
        if self.layout != layout {
            let resized = self.layout.map { $0.size != layout.size } ?? true
            self.layout = layout
            if resized { pebbles = nil }
            // The icon's targets move with the layout. A paused timeline would draw
            // this one frame and leave the icon where the old layout put it.
            if !isAnimating { Task { [weak self] in self?.wake() } }
        }
        var dt = now - lastStep
        lastStep = now
        if dt <= 0 || dt > 0.25 { dt = 1 / 60 }
        dt = min(dt, 1 / 30)

        reconcile(subject: subject, layout: layout, now: now)

        for id in motions.keys {
            if let at = motions[id]?.snipAt, now >= at {
                motions[id]?.snipAt = nil
                if phase != .gone {
                    SoundBoard.shared.play(.snip, volume: 0.8)
                    if let anchor = anchorPoint(layout) {
                        particles.append(Particle(kind: .spark, position: anchor, velocity: CGVector(dx: 40, dy: -60),
                                                  life: 0.22, radius: 1.4, shade: 1, stratum: .regenerates))
                    }
                }
            }
            if let at = motions[id]?.popAt, now >= at { pop(id, now: now) }
        }

        // Icon targets by phase.
        var target = layout.restIconCenter
        var scale = 1.0
        var alpha = 1.0
        let bob = reduceMotion ? 0 : CGFloat(sin(now * 2 * .pi / 2.6)) * 1.8
        switch phase {
        case .resting, .straining:
            target = dragTarget ?? layout.restIconCenter
        case .lifted:
            // The bob settles a few seconds after the lift, so a manifest left open
            // doesn't redraw the whole bed on every frame.
            let settling = CGFloat(max(0, 1 - (now - liftedAt) / Self.bobSettle))
            target = dragTarget ?? CGPoint(x: layout.liftedIconCenter.x, y: layout.liftedIconCenter.y + bob * settling)
        case .departing:
            target = reduceMotion ? layout.liftedIconCenter : CGPoint(x: layout.binMouth.x, y: layout.binMouth.y - 6 + bob)
            scale = reduceMotion ? 1 : 0.42
            alpha = reduceMotion ? 0.45 : 1
        case .swallowing:
            target = reduceMotion ? layout.liftedIconCenter : CGPoint(x: layout.binFrame.midX, y: layout.binFrame.midY)
            scale = reduceMotion ? 1 : 0.06
            alpha = 0
        case .gone:
            alpha = 0
        }
        if !placedIcon {
            icon = DampedPoint(layout.restIconCenter)
            placedIcon = true
        }
        icon.target = target
        iconScale.target = scale
        iconAlpha.target = alpha
        switch phase {
        case .departing: lid.target = 1
        case .lifted: if !isDragging { lid.target = 0 }
        case .resting, .straining, .gone: lid.target = 0
        case .swallowing: break
        }

        // Integrate in small steps so stiff springs stay stable.
        let steps = max(1, Int((dt / (1 / 240)).rounded(.up)))
        let h = dt / Double(steps)
        let carrying = isDragging && phase == .lifted
        for _ in 0..<steps {
            if reduceMotion {
                icon.snap()
                iconScale.snap()
                iconAlpha.approach(alpha, rate: 5 * h)
            } else {
                // Right after the soil gives, the icon leaps to the pointer on a looser
                // spring, so the release of tension is felt; then it tracks tightly.
                let leaping = carrying && now - liftedAt < 0.22
                let stiffness: Double = isDragging ? (leaping ? 420 : carrying ? 900 : 700) : (phase == .departing ? 220 : 260)
                icon.step(h, stiffness: stiffness, damping: isDragging && !leaping ? 0.9 : 0.62)
                iconScale.step(h, stiffness: 260, damping: 0.8)
                iconAlpha.step(h, stiffness: 300, damping: 1)
            }
            if reduceMotion {
                lid.snap()
                binWobble.snap()
            } else {
                lid.step(h, stiffness: 420, damping: 0.55)
                binWobble.step(h, stiffness: 300, damping: 0.25)
            }

            let anchor = anchorPoint(layout) ?? layout.restIconCenter
            for id in motions.keys {
                guard var motion = motions[id] else { continue }
                if motion.isOut {
                    motion.tip.target = CGPoint(x: anchor.x + motion.hang.dx * iconScale.value,
                                                y: anchor.y + motion.hang.dy * iconScale.value)
                }
                if reduceMotion {
                    motion.tip.snap()
                    motion.attach.snap()
                    motion.outness.snap()
                    motion.chosen.snap()
                } else {
                    motion.tip.step(h, stiffness: motion.isOut ? 150 : 240, damping: motion.isOut ? 0.36 : 0.85)
                    motion.attach.step(h, stiffness: 320, damping: 0.9)
                    motion.outness.step(h, stiffness: 200, damping: 0.8)
                    motion.chosen.step(h, stiffness: 500, damping: 1)
                }
                motions[id] = motion
            }
        }

        // Particles.
        particles = particles.compactMap { particle in
            var particle = particle
            particle.age += dt
            guard particle.age < particle.life else { return nil }
            if particle.kind != .puff {
                particle.velocity.dy += 900 * dt
                particle.position.x += particle.velocity.dx * dt
                particle.position.y += particle.velocity.dy * dt
            }
            return particle
        }

        if let start = shakeStart, now - start > 0.38 { shakeStart = nil }
        requestSettleIfQuiet(now: now)
    }

    private func reconcile(subject: RootBedSubject, layout: RootBedLayout, now: Double) {
        let ids = Set(subject.roots.map(\.id))
        var changed = false
        for id in motions.keys where !ids.contains(id) { motions[id] = nil }
        let gone = phase == .gone || phase == .departing || phase == .swallowing
        for (index, root) in subject.roots.enumerated() {
            guard let tip = layout.tips[root.id] else { continue }
            let chosenTarget: Double = if phase == .lifted || gone { outIDs.contains(root.id) ? 1 : 0 } else { root.chosen ? 1 : 0 }
            if var motion = motions[root.id] {
                if motion.chosen.target != chosenTarget { changed = true }
                motion.chosen.target = chosenTarget
                if !motion.isOut, motion.tip.target != tip.point {
                    motion.tip.target = tip.point
                    changed = true
                    // A resize moves the tips; follow without animating across the pane.
                    if hypot(motion.tip.value.x - tip.point.x, motion.tip.value.y - tip.point.y) > 80 { motion.tip.snap() }
                }
                motions[root.id] = motion
            } else {
                let hash = RootBedLayout.stableHash(root.id)
                let side: CGFloat = tip.point.x >= layout.restIconCenter.x ? 1 : -1
                let spread = CGFloat(8 + hash % 22) * side
                let length = 24 + RootBedLayout.thickness(bytes: root.bytes) * 3.2 + CGFloat(hash % 9)
                var motion = RootMotion(tip: DampedPoint(tip.point), hang: CGVector(dx: spread, dy: length),
                                        bytes: root.bytes, growStart: reduceMotion ? -1 : now + Double(index) * 0.025)
                motion.chosen = DampedValue(chosenTarget)
                if phase == .lifted, outIDs.contains(root.id) { motion.popAt = now + 0.05 }
                if gone {
                    motion.attach = DampedValue(0)
                    motion.growStart = -1
                }
                motions[root.id] = motion
                changed = true
            }
        }
        // A new measurement or a toggle arrives as a plain redraw; make sure the
        // timeline runs long enough to animate it.
        if changed, !isAnimating {
            Task { [weak self] in self?.wake() }
        }
    }

    private func requestSettleIfQuiet(now: Double) {
        guard isAnimating, !settleRequested, isQuiet(now: now) else { return }
        settleRequested = true
        Task { [weak self] in
            guard let self else { return }
            self.settleRequested = false
            if self.isQuiet(now: self.clock()) { self.isAnimating = false }
        }
    }

    private func isQuiet(now: Double) -> Bool {
        guard !isDragging, particles.isEmpty, shakeStart == nil else { return false }
        switch phase {
        case .straining, .departing, .swallowing: return false
        case .lifted where !reduceMotion && now - liftedAt < Self.bobSettle: return false
        default: break
        }
        guard icon.isSettled(0.3), iconScale.isSettled(0.002), iconAlpha.isSettled(0.002),
              lid.isSettled(0.002), binWobble.isSettled(0.002) else { return false }
        return motions.values.allSatisfy { motion in
            motion.popAt == nil && motion.snipAt == nil && now - motion.growStart > 0.32
                && (!motion.isOut || now - (motion.poppedAt ?? 0) > 1.4)
                && motion.tip.isSettled(0.3) && motion.attach.isSettled(0.002)
                && motion.outness.isSettled(0.002) && motion.chosen.isSettled(0.002)
        }
    }

    // MARK: Drawing

    /// Advances the simulation and draws one frame of the bed.
    func render(into context: inout GraphicsContext, subject: RootBedSubject, layout: RootBedLayout,
                image: NSImage, palette: SoilPalette, hovered: String?, reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        let now = clock()
        advance(subject: subject, layout: layout, now: now)

        drawSoil(&context, layout: layout, palette: palette)
        let lift = max(0, layout.restIconCenter.y - icon.y.value)
        let opening = phase == .gone || phase == .departing || phase == .swallowing ? 1 : min(1, lift / 18)
        if subject.lock == .protectedApp {
            drawConcrete(&context, layout: layout, palette: palette)
        } else {
            drawHole(&context, layout: layout, palette: palette, opening: opening)
        }
        if phase == .straining, strain > 0.02 { drawMound(&context, layout: layout, palette: palette) }

        let movedAway = departed?.movedRootIDs ?? []
        let anchor = anchorPoint(layout) ?? layout.restIconCenter
        let ordered = subject.roots.sorted { $0.bytes < $1.bytes }
        // Roots still in the soil first, then the bin, then anything in the air.
        for root in ordered where motions[root.id]?.isOut != true {
            if (phase == .gone || phase == .swallowing), movedAway.contains(root.id) { continue }
            drawRoot(&context, root: root, layout: layout, palette: palette, anchor: anchor,
                     hovered: hovered == root.id, now: now)
        }
        drawBin(&context, layout: layout, palette: palette)
        if iconAlpha.value > 0.01 {
            for root in ordered where motions[root.id]?.isOut == true {
                drawRoot(&context, root: root, layout: layout, palette: palette, anchor: anchor,
                         hovered: hovered == root.id, now: now)
            }
            drawIcon(&context, image: image, layout: layout, now: now)
        }
        drawParticles(&context, palette: palette)
    }

    private func anchorPoint(_ layout: RootBedLayout) -> CGPoint? {
        guard placedIcon else { return nil }
        let scale = iconScale.value
        return CGPoint(x: icon.x.value + shakeOffset(), y: icon.y.value + (RootBedLayout.iconSize / 2 - 5) * scale)
    }

    private func shakeOffset() -> CGFloat {
        // In the last fifth of the pull the app trembles, so you can feel the soil about to give.
        if phase == .straining, strain > 0.8, !reduceMotion {
            return CGFloat(sin(clock() * 2 * .pi * 22) * (strain - 0.8) * 7)
        }
        guard let start = shakeStart else { return 0 }
        let t = clock() - start
        guard t > 0, t < 0.38 else { return 0 }
        return CGFloat(7 * sin(t * 2 * .pi * 13) * exp(-t * 9))
    }

    private func drawSoil(_ context: inout GraphicsContext, layout: RootBedLayout, palette: SoilPalette) {
        let width = layout.size.width
        for (index, band) in layout.bands.enumerated() {
            var path = Path()
            path.move(to: CGPoint(x: 0, y: boundary(index, x: 0, layout: layout)))
            for x in stride(from: 0, through: width + 6, by: 6) {
                path.addLine(to: CGPoint(x: x, y: boundary(index, x: x, layout: layout)))
            }
            let bottom = index + 1 < layout.bands.count ? index + 1 : nil
            for x in stride(from: width + 6, through: 0, by: -6) {
                path.addLine(to: CGPoint(x: x, y: bottom.map { boundary($0, x: x, layout: layout) } ?? layout.size.height))
            }
            path.closeSubpath()
            context.fill(path, with: .color(palette.bands[band.stratum.rawValue].color))
        }

        for pebble in pebbleField(layout) {
            let base = palette.bands[pebble.band]
            let tone = pebble.shade > 0 ? base.mixed(with: palette.ivory, pebble.shade * 0.16)
                : base.mixed(with: palette.hole, -pebble.shade * 0.35)
            let rect = CGRect(x: pebble.center.x - pebble.size.width / 2, y: pebble.center.y - pebble.size.height / 2,
                              width: pebble.size.width, height: pebble.size.height)
            context.fill(Path(ellipseIn: rect), with: .color(tone.color))
        }

        // The ground edge, with a soft shadow under it.
        var edge = Path()
        edge.move(to: CGPoint(x: 0, y: layout.groundY))
        for x in stride(from: 0, through: width, by: 4) {
            edge.addLine(to: CGPoint(x: x, y: layout.groundY + 0.7 * sin(x / 9)))
        }
        let shade = CGRect(x: 0, y: layout.groundY, width: width, height: 10)
        context.fill(Path(shade), with: .linearGradient(
            Gradient(colors: [palette.hole.withAlpha(0.28).color, palette.hole.withAlpha(0).color]),
            startPoint: CGPoint(x: 0, y: shade.minY), endPoint: CGPoint(x: 0, y: shade.maxY)))
        context.stroke(edge, with: .color(palette.groundEdge.color), lineWidth: palette.highContrast ? 2 : 1.3)
    }

    private func boundary(_ index: Int, x: CGFloat, layout: RootBedLayout) -> CGFloat {
        let top = layout.bands[index].top
        guard index > 0 else { return top }
        let phase = CGFloat(index) * 1.7
        return top + 2.4 * sin(x / 31 + phase) + 1.2 * sin(x / 11 + phase * 0.4)
    }

    private func pebbleField(_ layout: RootBedLayout) -> [Pebble] {
        if let pebbles, pebbles.size == layout.size { return pebbles.items }
        var noise = PebbleNoise(seed: 0xD1A7)
        var items: [Pebble] = []
        for band in layout.bands {
            let area = layout.size.width * band.height
            let grains = Int(area / 240)
            for _ in 0..<grains {
                let radius = 0.6 + noise.unit() * 1.1
                items.append(Pebble(center: CGPoint(x: noise.unit() * layout.size.width,
                                                    y: band.top + 3 + noise.unit() * max(band.height - 6, 1)),
                                    size: CGSize(width: radius * 2, height: radius * 1.6),
                                    shade: noise.unit() * 2 - 1, band: band.stratum.rawValue))
            }
            let stones = Int(area / 5_500) * (band.stratum.rawValue + 1) / 2
            for _ in 0..<stones {
                let width = 3 + noise.unit() * 5 * CGFloat(band.stratum.rawValue + 1) / 2
                items.append(Pebble(center: CGPoint(x: noise.unit() * layout.size.width,
                                                    y: band.top + 5 + noise.unit() * max(band.height - 10, 1)),
                                    size: CGSize(width: width, height: width * (0.55 + noise.unit() * 0.25)),
                                    shade: -0.6 + noise.unit() * 0.4, band: band.stratum.rawValue))
            }
        }
        pebbles = (layout.size, items)
        return items
    }

    private func drawHole(_ context: inout GraphicsContext, layout: RootBedLayout, palette: SoilPalette, opening: CGFloat) {
        guard opening > 0.02 else { return }
        let center = CGPoint(x: layout.restIconCenter.x, y: layout.groundY + 2)
        let size = CGSize(width: 50 * opening, height: 11 * opening)
        let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        context.fill(Path(ellipseIn: rect), with: .color(palette.hole.withAlpha(0.85).color))
        var rim = Path()
        rim.addArc(center: center, radius: size.width / 2, startAngle: .degrees(200), endAngle: .degrees(340), clockwise: false)
        context.stroke(rim.applying(CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(CGAffineTransform(scaleX: 1, y: size.height / max(size.width, 1)))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y + 1))),
                       with: .color(palette.groundEdge.withAlpha(0.7).color), lineWidth: 1)
        // A few crumbs thrown up around the rim.
        for index in 0..<7 {
            let angle = Double(index) / 7 * .pi + 0.2
            let point = CGPoint(x: center.x + cos(angle) * (size.width / 2 + 5 + CGFloat(index % 3) * 3),
                                y: layout.groundY - 1 - CGFloat(index % 2) * 1.5)
            let crumb = CGRect(x: point.x - 1.6 * opening, y: point.y - 1.2 * opening, width: 3.2 * opening, height: 2.4 * opening)
            context.fill(Path(ellipseIn: crumb), with: .color(palette.bands[0].mixed(with: palette.hole, 0.2).color))
        }
    }

    private func drawMound(_ context: inout GraphicsContext, layout: RootBedLayout, palette: SoilPalette) {
        let x = layout.restIconCenter.x
        let height = CGFloat(strain) * 6
        var mound = Path()
        mound.move(to: CGPoint(x: x - 34, y: layout.groundY + 1))
        mound.addQuadCurve(to: CGPoint(x: x + 34, y: layout.groundY + 1), control: CGPoint(x: x, y: layout.groundY - height * 2))
        mound.closeSubpath()
        context.fill(mound, with: .color(palette.bands[0].color))
        context.stroke(mound, with: .color(palette.groundEdge.color), lineWidth: 1)
        // Cracks open as the strain builds.
        for index in 0..<4 {
            let start = CGPoint(x: x - 20 + CGFloat(index) * 13, y: layout.groundY - height * 0.6)
            var crack = Path()
            crack.move(to: start)
            crack.addLine(to: CGPoint(x: start.x + (index.isMultiple(of: 2) ? 3 : -3), y: start.y + 2 + CGFloat(strain) * 6))
            context.stroke(crack, with: .color(palette.hole.withAlpha(0.6).color), lineWidth: 0.9)
        }
    }

    private func drawConcrete(_ context: inout GraphicsContext, layout: RootBedLayout, palette: SoilPalette) {
        let rect = CGRect(x: layout.restIconCenter.x - 50, y: layout.groundY - 5, width: 100, height: 11)
        let slab = Path(roundedRect: rect, cornerRadius: 2)
        context.fill(slab, with: .color(palette.concrete.color))
        var noise = PebbleNoise(seed: 0xC0C0)
        for _ in 0..<40 {
            let point = CGPoint(x: rect.minX + noise.unit() * rect.width, y: rect.minY + 2 + noise.unit() * (rect.height - 4))
            let size = 0.6 + noise.unit() * 1.2
            context.fill(Path(ellipseIn: CGRect(x: point.x, y: point.y, width: size, height: size)),
                         with: .color(palette.concrete.mixed(with: palette.hole, 0.25 + noise.unit() * 0.2).color))
        }
        context.stroke(slab, with: .color(palette.concrete.mixed(with: palette.hole, 0.45).color), lineWidth: 1)
        var lip = Path()
        lip.move(to: CGPoint(x: rect.minX + 1, y: rect.minY + 0.5))
        lip.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.minY + 0.5))
        context.stroke(lip, with: .color(palette.ivory.withAlpha(0.55).color), lineWidth: 1)
    }

    private func drawRoot(_ context: inout GraphicsContext, root: BedRoot, layout: RootBedLayout, palette: SoilPalette,
                          anchor: CGPoint, hovered: Bool, now: Double) {
        guard let motion = motions[root.id], let tip = layout.tips[root.id] else { return }
        let growth = motion.growStart < 0 ? 1 : min(1, max(0, (now - motion.growStart) / 0.28))
        let eased = 1 - pow(1 - growth, 3)
        guard eased > 0.01 else { return }

        let end = motion.tip.point
        let attach = CGFloat(motion.attach.value)
        // Once snapped loose, a root's upper end drops back to the top of its own lane:
        // a cut root left standing in the soil.
        let loose = CGPoint(x: tip.laneX - CGFloat(tip.stratum.rawValue) * 1.2,
                            y: min(tip.point.y - 10, layout.groundY + 30 + CGFloat(tip.stratum.rawValue) * 2.5))
        let spreadX = max(-9, min(9, (end.x - anchor.x) * 0.06))
        let attached = CGPoint(x: anchor.x + spreadX, y: anchor.y)
        let start = CGPoint(x: loose.x + (attached.x - loose.x) * attach, y: loose.y + (attached.y - loose.y) * attach)

        // In the soil a root sweeps sideways just under the surface, runs down its lane
        // between the label columns and hooks into its tip. Under strain it pulls taut;
        // once out it blends toward a hanging curve.
        let depth = CGFloat(tip.stratum.rawValue)
        let lane = CGPoint(x: tip.laneX, y: min(end.y - 8, layout.groundY + 23 + depth * 2.5))
        var path = Self.sample(start, CGPoint(x: start.x, y: start.y + 14),
                               CGPoint(x: lane.x, y: lane.y - 12), lane, count: 10)
        let wander = Double(RootBedLayout.stableHash(root.id) % 628) / 100
        let descent = Self.sample(lane, CGPoint(x: lane.x, y: lane.y + (end.y - lane.y) * 0.75),
                                  CGPoint(x: lane.x + (end.x - lane.x) * 0.2, y: end.y - 5), end, count: 16)
        path += descent.enumerated().dropFirst().map { index, point in
            // A slight wander down the lane, fading out before the tip.
            let fade = CGFloat(min(1, Double(descent.count - 1 - index) / 4))
            return CGPoint(x: point.x + 1.6 * fade * CGFloat(sin(Double(point.y) / 15 + wander)), y: point.y)
        }
        if phase == .straining, root.chosen, motion.attach.value > 0.5 {
            let taut = CGFloat(strain) * 0.75
            path = path.enumerated().map { index, point in
                point.lerp(start.lerp(end, CGFloat(index) / CGFloat(path.count - 1)), taut)
            }
        }
        let outness = CGFloat(motion.outness.value)
        if outness > 0.001 {
            let drop = max(8, end.y - start.y)
            let hanging = Self.sample(start, CGPoint(x: start.x + (end.x - start.x) * 0.15, y: start.y + drop * 0.6),
                                      CGPoint(x: end.x + (start.x - end.x) * 0.1, y: end.y - max(6, drop * 0.25)), end,
                                      count: path.count)
            path = zip(path, hanging).map { $0.lerp($1, outness) }
        }

        let chosen = motion.chosen.value
        let scale = motion.isOut ? CGFloat(iconScale.value) : 1
        let base = RootBedLayout.thickness(bytes: root.bytes) * (hovered ? 1.2 : 1) * scale
        let tipWidth = max(1, base * 0.32)
        let points = Array(path.prefix(max(2, Int((Double(path.count) * eased).rounded(.up)))))

        let locked = root.availability == .locked || root.availability == .unavailable || root.availability == .unmeasured
        if chosen >= 0.5, !locked {
            let fill = palette.stay.mixed(with: palette.ivory, chosen)
            let body = Self.taper(points, from: base, to: tipWidth)
            context.fill(body, with: .color(fill.color))
            // A thin darker skin keeps the root's edge against white air in the light appearance.
            context.stroke(body, with: .color(palette.rind.color), lineWidth: 0.8)
            // A thin highlight along one side reads as a round root lit from above.
            let highlight = Self.offset(points, by: base * 0.22, from: base, to: tipWidth)
            context.stroke(Self.polyline(highlight), with: .color(Color.white.opacity(0.35)), lineWidth: 0.7)
            if base > 3.5 { drawRootlets(&context, points: points, width: base, color: fill, id: root.id) }
        } else {
            // Roots that stay are quieter than the ones that move: thinner, dashed, dimmer.
            let color = locked ? palette.stone : palette.stay.mixed(with: palette.ivory, chosen * 0.6)
            let width = max(1.1, base * 0.4) + (palette.highContrast ? 0.6 : 0)
            context.stroke(Self.polyline(points), with: .color(color.withAlpha(palette.highContrast ? 1 : 0.7).color),
                           style: StrokeStyle(lineWidth: width, lineCap: .round, dash: [3.5, 3.5]))
        }

        guard eased > 0.98, let last = points.last else { return }
        if root.availability == .explicitOnly, points.count > 12 {
            let knot = points[Int(Double(points.count) * 0.62)]
            let radius = max(2.5, base * 0.55 + 1.5)
            context.fill(Path(ellipseIn: CGRect(x: knot.x - radius, y: knot.y - radius, width: radius * 2, height: radius * 2)),
                         with: .color((chosen >= 0.5 ? palette.ivory : palette.stay).color))
        }
        switch root.availability {
        case .unmeasured:
            drawStone(&context, at: last, radius: 9, palette: palette, seed: root.id)
        case .locked, .unavailable:
            drawStone(&context, at: last, radius: 5, palette: palette, seed: root.id)
        default:
            if motion.isOut {
                if let popped = motion.poppedAt, now - popped < 1.4 {
                    // A clump of soil still clinging to the tip, falling away.
                    let fade = 1 - (now - popped) / 1.4
                    let size = (4 + base * 0.5) * CGFloat(fade)
                    context.fill(Path(ellipseIn: CGRect(x: last.x - size / 2, y: last.y - size * 0.3, width: size, height: size * 0.8)),
                                 with: .color(palette.bands[tip.stratum.rawValue].withAlpha(fade).color))
                }
            } else if chosen >= 0.5 {
                let radius = tipWidth / 2 + 2.2
                context.fill(Path(ellipseIn: CGRect(x: last.x - radius, y: last.y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(palette.ivory.color))
                if phase == .straining, strain > 0.05 { drawCracks(&context, at: last, palette: palette, id: root.id) }
            } else {
                context.stroke(Path(ellipseIn: CGRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)),
                               with: .color(palette.stay.color), lineWidth: 1.2)
            }
        }
    }

    private func drawRootlets(_ context: inout GraphicsContext, points: [CGPoint], width: CGFloat, color: RGBA, id: String) {
        let hash = RootBedLayout.stableHash(id)
        for (index, fraction) in [0.42, 0.63, 0.81].enumerated() {
            let position = Int(Double(points.count - 1) * fraction)
            guard position > 0, position < points.count - 1 else { continue }
            let point = points[position]
            let direction = CGPoint(x: points[position + 1].x - points[position - 1].x, y: points[position + 1].y - points[position - 1].y)
            let length = hypot(direction.x, direction.y)
            guard length > 0 else { continue }
            let side: CGFloat = (hash >> UInt64(index)) & 1 == 0 ? 1 : -1
            let normal = CGPoint(x: -direction.y / length * side, y: direction.x / length * side)
            let hair = CGFloat(5 + (hash >> UInt64(index * 3)) % 7) * min(1.4, width / 5)
            var path = Path()
            path.move(to: point)
            path.addQuadCurve(to: CGPoint(x: point.x + normal.x * hair + direction.x / length * hair * 0.6,
                                          y: point.y + normal.y * hair + direction.y / length * hair * 0.6),
                              control: CGPoint(x: point.x + normal.x * hair * 0.6, y: point.y + normal.y * hair * 0.6))
            context.stroke(path, with: .color(color.withAlpha(0.8).color), lineWidth: 0.8)
        }
    }

    private func drawCracks(_ context: inout GraphicsContext, at point: CGPoint, palette: SoilPalette, id: String) {
        let hash = Double(RootBedLayout.stableHash(id) % 100) / 100
        for index in 0..<3 {
            let angle = (-150 + Double(index) * 55 + hash * 30) * .pi / 180
            let length = 3 + CGFloat(strain) * 8
            var crack = Path()
            crack.move(to: CGPoint(x: point.x + cos(angle) * 3, y: point.y + sin(angle) * 3))
            crack.addLine(to: CGPoint(x: point.x + cos(angle) * (3 + length), y: point.y + sin(angle) * (3 + length)))
            context.stroke(crack, with: .color(palette.hole.withAlpha(0.75).color), lineWidth: 0.9)
        }
    }

    private func drawStone(_ context: inout GraphicsContext, at point: CGPoint, radius: CGFloat, palette: SoilPalette, seed: String) {
        let hash = RootBedLayout.stableHash(seed)
        var path = Path()
        for index in 0..<7 {
            let angle = Double(index) / 7 * 2 * .pi
            let wobble = 0.78 + CGFloat((hash >> UInt64(index * 4)) % 5) * 0.06
            let vertex = CGPoint(x: point.x + cos(angle) * radius * wobble, y: point.y + sin(angle) * radius * wobble * 0.8)
            if index == 0 { path.move(to: vertex) } else { path.addLine(to: vertex) }
        }
        path.closeSubpath()
        context.fill(path, with: .color(palette.stone.color))
        context.stroke(path, with: .color(palette.stone.mixed(with: palette.hole, 0.5).color), lineWidth: 0.8)
    }

    private func drawBin(_ context: inout GraphicsContext, layout: RootBedLayout, palette: SoilPalette) {
        let frame = layout.binFrame
        var bin = context
        let pivot = CGPoint(x: frame.midX, y: frame.maxY)
        bin.translateBy(x: pivot.x, y: pivot.y)
        bin.rotate(by: .radians(binWobble.value * 0.05))
        bin.translateBy(x: -pivot.x, y: -pivot.y)

        context.fill(Path(ellipseIn: CGRect(x: frame.minX - 2, y: frame.maxY - 2, width: frame.width + 4, height: 5)),
                     with: .color(palette.hole.withAlpha(0.25).color))

        let top = frame.minY + 6
        let inset = frame.width * 0.11
        var body = Path()
        body.move(to: CGPoint(x: frame.minX, y: top))
        body.addLine(to: CGPoint(x: frame.maxX, y: top))
        body.addLine(to: CGPoint(x: frame.maxX - inset, y: frame.maxY - 3))
        body.addQuadCurve(to: CGPoint(x: frame.maxX - inset - 3, y: frame.maxY), control: CGPoint(x: frame.maxX - inset, y: frame.maxY))
        body.addLine(to: CGPoint(x: frame.minX + inset + 3, y: frame.maxY))
        body.addQuadCurve(to: CGPoint(x: frame.minX + inset, y: frame.maxY - 3), control: CGPoint(x: frame.minX + inset, y: frame.maxY))
        body.closeSubpath()
        bin.fill(body, with: .color(palette.bin.color))
        bin.stroke(body, with: .color(palette.binEdge.color), lineWidth: 1)
        for fraction in [0.3, 0.5, 0.7] as [CGFloat] {
            var rib = Path()
            let x = frame.minX + frame.width * fraction
            rib.move(to: CGPoint(x: x, y: top + 4))
            rib.addLine(to: CGPoint(x: frame.midX + (x - frame.midX) * 0.78, y: frame.maxY - 4))
            bin.stroke(rib, with: .color(palette.binEdge.withAlpha(0.6).color), lineWidth: 0.9)
        }

        var lidContext = bin
        let hinge = CGPoint(x: frame.minX - 2, y: frame.minY + 5)
        lidContext.translateBy(x: hinge.x, y: hinge.y)
        lidContext.rotate(by: .radians(-lid.value * 0.8))
        lidContext.translateBy(x: -hinge.x, y: -hinge.y)
        let lidRect = CGRect(x: frame.minX - 2, y: frame.minY + 1, width: frame.width + 4, height: 4.5)
        lidContext.fill(Path(roundedRect: lidRect, cornerRadius: 2), with: .color(palette.bin.color))
        lidContext.stroke(Path(roundedRect: lidRect, cornerRadius: 2), with: .color(palette.binEdge.color), lineWidth: 1)
        let handle = CGRect(x: frame.midX - 5, y: frame.minY - 2, width: 10, height: 3.5)
        lidContext.fill(Path(roundedRect: handle, cornerRadius: 1.5), with: .color(palette.binEdge.color))
    }

    private func drawIcon(_ context: inout GraphicsContext, image: NSImage, layout: RootBedLayout, now: Double) {
        let lift = max(0, layout.restIconCenter.y - icon.y.value)
        // Shadow on the ground: tighter and fainter the higher the app goes.
        if phase != .swallowing {
            let spread = max(0.2, 1 - lift / 170) * CGFloat(iconScale.value)
            let shadow = CGRect(x: icon.x.value - 25 * spread, y: layout.groundY - 2, width: 50 * spread, height: 6)
            context.fill(Path(ellipseIn: shadow), with: .color(Color.black.opacity(0.28 * Double(max(0, 1 - lift / 140)) * iconAlpha.value)))
        }

        var drawing = context
        drawing.opacity = iconAlpha.value
        let center = CGPoint(x: icon.x.value + shakeOffset(), y: icon.y.value)
        drawing.translateBy(x: center.x, y: center.y)
        let tilt = max(-0.2, min(0.2, icon.x.velocity * 0.0009))
        drawing.rotate(by: .radians(reduceMotion ? 0 : tilt))
        let pickup: CGFloat = isDragging && phase != .straining ? 1.05 : 1
        let scale = CGFloat(iconScale.value) * pickup
        drawing.scaleBy(x: scale, y: scale)
        if lift > 4 {
            let height = min(1, lift / 60)
            drawing.addFilter(.shadow(color: .black.opacity(0.3 * height), radius: 7 * height, x: 0, y: 5 * height))
        }
        let size = RootBedLayout.iconSize
        drawing.draw(Image(nsImage: image), in: CGRect(x: -size / 2, y: -size / 2, width: size, height: size))
    }

    private func drawParticles(_ context: inout GraphicsContext, palette: SoilPalette) {
        for particle in particles {
            let fade = 1 - particle.age / particle.life
            switch particle.kind {
            case .grain:
                let base = palette.bands[particle.stratum.rawValue]
                let tone = particle.shade > 0 ? base.mixed(with: palette.ivory, particle.shade * 0.3)
                    : base.mixed(with: palette.hole, -particle.shade * 0.4)
                let r = particle.radius
                context.fill(Path(ellipseIn: CGRect(x: particle.position.x - r, y: particle.position.y - r, width: r * 2, height: r * 2)),
                             with: .color(tone.withAlpha(min(1, fade * 1.6)).color))
            case .puff:
                let r = particle.radius + CGFloat(particle.age / particle.life) * 15
                context.stroke(Path(ellipseIn: CGRect(x: particle.position.x - r, y: particle.position.y - r * 0.7, width: r * 2, height: r * 1.4)),
                               with: .color(palette.ivory.withAlpha(0.45 * fade).color), lineWidth: 1)
            case .spark:
                let r = particle.radius
                context.fill(Path(ellipseIn: CGRect(x: particle.position.x - r, y: particle.position.y - r, width: r * 2, height: r * 2)),
                             with: .color(palette.ivory.withAlpha(fade).color))
            }
        }
    }

    private func spawnGrains(at point: CGPoint, stratum: Stratum, count: Int, spread: Double) {
        guard !reduceMotion else { return }
        var noise = PebbleNoise(seed: UInt64(abs(Int(point.x * 31 + point.y * 17))) &+ UInt64(particles.count) &+ 7)
        for _ in 0..<count {
            let angle = (-90 + (noise.unit() * 2 - 1) * 70 * spread) * .pi / 180
            let speed = 90 + noise.unit() * 200
            particles.append(Particle(kind: .grain, position: point,
                                      velocity: CGVector(dx: cos(angle) * speed, dy: sin(angle) * speed),
                                      life: 0.55 + noise.unit() * 0.35, radius: 0.8 + noise.unit() * 1.4,
                                      shade: noise.unit() * 2 - 1, stratum: stratum))
        }
        wake()
    }

    // MARK: Geometry helpers

    static func sample(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint, count: Int) -> [CGPoint] {
        (0..<count).map { index in
            let t = CGFloat(index) / CGFloat(max(count - 1, 1))
            let u = 1 - t
            let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
            return CGPoint(x: a * p0.x + b * c1.x + c * c2.x + d * p3.x, y: a * p0.y + b * c1.y + c * c2.y + d * p3.y)
        }
    }

    static func taper(_ points: [CGPoint], from start: CGFloat, to end: CGFloat) -> Path {
        let left = offset(points, by: 0.5, from: start, to: end, fraction: true)
        let right = offset(points, by: -0.5, from: start, to: end, fraction: true)
        var path = Path()
        guard let first = left.first else { return path }
        path.move(to: first)
        left.dropFirst().forEach { path.addLine(to: $0) }
        right.reversed().forEach { path.addLine(to: $0) }
        path.closeSubpath()
        return path
    }

    /// Points offset sideways along the curve. With `fraction`, `amount` is a share of the local width.
    static func offset(_ points: [CGPoint], by amount: CGFloat, from start: CGFloat, to end: CGFloat,
                       fraction: Bool = false) -> [CGPoint] {
        points.indices.map { index in
            let previous = points[max(0, index - 1)]
            let next = points[min(points.count - 1, index + 1)]
            let dx = next.x - previous.x, dy = next.y - previous.y
            let length = max(hypot(dx, dy), 0.0001)
            let t = CGFloat(index) / CGFloat(max(points.count - 1, 1))
            let width = start + (end - start) * t
            let distance = fraction ? width * amount : amount * (width / max(start, 0.0001))
            return CGPoint(x: points[index].x - dy / length * distance, y: points[index].y + dx / length * distance)
        }
    }

    static func polyline(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        points.dropFirst().forEach { path.addLine(to: $0) }
        return path
    }

    /// How hard the app is to pull, from 0 (nothing chosen) to 1 (gigabytes of roots).
    static func weight(_ subject: RootBedSubject) -> Double {
        let bytes = subject.chosenRoots.reduce(Int64(0)) { $0 + $1.bytes }
        guard bytes > 0 else { return 0 }
        return min(1, max(0, log10(Double(bytes)) - 4) / 5)
    }

    /// Pointer travel before the soil gives: 52 pt for an app alone, up to 72 pt for a heavy one.
    static func uprootThreshold(_ subject: RootBedSubject) -> CGFloat {
        CGFloat(52 + 20 * weight(subject))
    }

    static func sizeBucket(_ bytes: Int64) -> Int {
        switch bytes {
        case ..<100_000: 0
        case ..<10_000_000: 1
        case ..<200_000_000: 2
        case ..<2_000_000_000: 3
        default: 4
        }
    }
}

// MARK: - Simulation types

struct DampedValue {
    var value: Double
    var velocity: Double = 0
    var target: Double

    init(_ value: Double) {
        self.value = value
        self.target = value
    }

    mutating func step(_ dt: Double, stiffness: Double, damping ratio: Double) {
        let acceleration = -stiffness * (value - target) - 2 * ratio * stiffness.squareRoot() * velocity
        velocity += acceleration * dt
        value += velocity * dt
    }

    mutating func snap() {
        value = target
        velocity = 0
    }

    mutating func approach(_ goal: Double, rate: Double) {
        target = goal
        value += max(-rate, min(rate, goal - value))
        velocity = 0
    }

    func isSettled(_ tolerance: Double) -> Bool {
        abs(value - target) < tolerance && abs(velocity) < tolerance * 10
    }
}

struct DampedPoint {
    var x: DampedValue
    var y: DampedValue

    init(_ point: CGPoint) {
        x = DampedValue(point.x)
        y = DampedValue(point.y)
    }

    var point: CGPoint { CGPoint(x: x.value, y: y.value) }
    var value: CGPoint { point }

    var target: CGPoint {
        get { CGPoint(x: x.target, y: y.target) }
        set {
            x.target = newValue.x
            y.target = newValue.y
        }
    }

    mutating func step(_ dt: Double, stiffness: Double, damping: Double) {
        x.step(dt, stiffness: stiffness, damping: damping)
        y.step(dt, stiffness: stiffness, damping: damping)
    }

    mutating func snap() {
        x.snap()
        y.snap()
    }

    func isSettled(_ tolerance: Double) -> Bool { x.isSettled(tolerance) && y.isSettled(tolerance) }
}

private struct RootMotion {
    var tip: DampedPoint
    var hang: CGVector
    var bytes: Int64
    /// When the root started growing in; negative means fully grown.
    var growStart: Double
    var chosen = DampedValue(0)
    var attach = DampedValue(1)
    var outness = DampedValue(0)
    var isOut = false
    var popAt: Double?
    var popIndex = 0
    var snipAt: Double?
    var poppedAt: Double?
}

private struct Particle {
    enum Kind { case grain, puff, spark }

    let kind: Kind
    var position: CGPoint
    var velocity: CGVector
    var age: Double = 0
    let life: Double
    let radius: CGFloat
    let shade: Double
    let stratum: Stratum

    init(kind: Kind, position: CGPoint, velocity: CGVector, life: Double, radius: CGFloat, shade: Double, stratum: Stratum) {
        self.kind = kind
        self.position = position
        self.velocity = velocity
        self.life = life
        self.radius = radius
        self.shade = shade
        self.stratum = stratum
    }
}

private struct Pebble {
    let center: CGPoint
    let size: CGSize
    let shade: Double
    let band: Int
}

private struct PebbleNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37 : seed }

    mutating func unit() -> CGFloat {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return CGFloat(state % 100_000) / 100_000
    }
}

private extension CGPoint {
    func lerp(_ other: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: x + (other.x - x) * t, y: y + (other.y - y) * t)
    }
}

// MARK: - Palette

/// A color as plain components, so the bed can mix colors on macOS 14
/// (`Color.mix` needs macOS 15).
struct RGBA: Equatable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double = 1

    init(_ hex: UInt32, alpha: Double = 1) {
        red = Double((hex >> 16) & 0xff) / 255
        green = Double((hex >> 8) & 0xff) / 255
        blue = Double(hex & 0xff) / 255
        self.alpha = alpha
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }

    func mixed(with other: RGBA, _ amount: Double) -> RGBA {
        let t = max(0, min(1, amount))
        var mixed = self
        mixed.red += (other.red - red) * t
        mixed.green += (other.green - green) * t
        mixed.blue += (other.blue - blue) * t
        mixed.alpha += (other.alpha - alpha) * t
        return mixed
    }

    func withAlpha(_ value: Double) -> RGBA {
        var copy = self
        copy.alpha = max(0, min(1, value))
        return copy
    }
}

/// The bed's materials. The soil is a tonal ramp that darkens with depth, so the
/// deepest stratum — the one that may hold the user's own data — reads as bedrock.
/// Chosen roots are ivory against it in both appearances; roots that stay are
/// dashed, so the difference never depends on color alone.
struct SoilPalette {
    let bands: [RGBA]
    let groundEdge: RGBA
    let ivory: RGBA
    /// The skin around an ivory root.
    let rind: RGBA
    let stay: RGBA
    let stone: RGBA
    let concrete: RGBA
    let bin: RGBA
    let binEdge: RGBA
    let hole: RGBA
    let highContrast: Bool

    init(_ scheme: ColorScheme, contrast: ColorSchemeContrast) {
        highContrast = contrast == .increased
        hole = RGBA(0x140E0A)
        ivory = RGBA(0xFBF3E1)
        if scheme == .dark {
            bands = [RGBA(0x54463B), RGBA(0x483B31), RGBA(0x3B3028), RGBA(0x2D241E)]
            rind = RGBA(0x2D241E).withAlpha(0.7)
            groundEdge = highContrast ? RGBA(0xD9C7AE) : RGBA(0x8A7865)
            stay = highContrast ? RGBA(0xC9B49C) : RGBA(0xA08C78)
            stone = RGBA(0x7D776F)
            concrete = RGBA(0x6F6C67)
            bin = RGBA(0x5F646B)
            binEdge = RGBA(0xAEB3BA)
        } else {
            bands = [RGBA(0x85715E), RGBA(0x74614F), RGBA(0x5F4E40), RGBA(0x4A3C31)]
            rind = RGBA(0x8C7560)
            groundEdge = highContrast ? RGBA(0x3A2E25) : RGBA(0xC4B39D)
            stay = highContrast ? RGBA(0x1F1712) : RGBA(0x3A2E25)
            stone = RGBA(0xA9A298)
            concrete = RGBA(0xBDB9B2)
            bin = RGBA(0xA2A6AD)
            binEdge = RGBA(0x5E636A)
        }
    }
}
