import CoreGraphics
import Foundation

/// The soil strata of the Uproot bed, from shallow to deep.
///
/// Depth shows how much a related item is worth keeping. Shallow items rebuild
/// themselves; the deepest ones may hold the user's own data. The titles use the
/// user's vocabulary, not the metaphor's: "Caches & logs", never "Topsoil".
enum Stratum: Int, CaseIterable, Comparable, Sendable {
    case regenerates
    case settings
    case integrations
    case personal

    init(_ category: RelatedCategory) {
        switch category {
        case .cache, .logs, .diagnostics: self = .regenerates
        case .preferences, .savedState: self = .settings
        case .scripts, .launchAgent, .preferencePane, .plugin, .quickLook: self = .integrations
        case .support, .webData, .container: self = .personal
        }
    }

    static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }

    var title: String {
        switch self {
        case .regenerates: "Caches & logs"
        case .settings: "Settings"
        case .integrations: "Integrations"
        case .personal: "Your data"
        }
    }

    var note: String {
        switch self {
        case .regenerates: "Rebuilt as needed"
        case .settings: "Preferences and window state"
        case .integrations: "Helpers, plug-ins and extensions"
        case .personal: "Documents, sign-ins and saved data"
        }
    }
}

/// Why none of an app's related files can be chosen.
enum RootLock: Equatable, Sendable {
    case protectedApp
    case sharedWithCopy
    case discoveryIncomplete

    var explanation: String {
        switch self {
        case .protectedApp: "Part of macOS. Uninstall shows its size but won’t move it."
        case .sharedWithCopy: "Another copy uses the same bundle ID, so these files stay."
        case .discoveryIncomplete: "Some app folders couldn’t be scanned, so these files stay."
        }
    }
}

/// Whether one related item can be chosen, and how.
enum RootAvailability: Equatable, Sendable {
    case selectable
    /// Partly unreadable: it moves only when the user picks it by hand.
    case explicitOnly
    /// An app container that hasn't been measured yet.
    case unmeasured
    /// Its identity couldn't be verified.
    case unavailable
    /// The whole app's related files are locked (see `RootLock`).
    case locked

    var isChoosable: Bool { self == .selectable || self == .explicitOnly }
}

/// One related item as the bed draws it.
struct BedRoot: Identifiable, Sendable {
    let item: RelatedItem
    let label: String
    let chosen: Bool
    let availability: RootAvailability

    var id: String { item.id }
    var stratum: Stratum { Stratum(item.category) }
    var bytes: Int64 { item.usage.bytes }
}

/// Everything the bed needs to draw one app.
struct RootBedSubject {
    let app: InstalledApp
    let bundleUsage: DiskUsage?
    let roots: [BedRoot]
    let isMeasured: Bool
    let lock: RootLock?
    let isRunning: Bool

    var chosenRoots: [BedRoot] { roots.filter(\.chosen) }

    /// Builds the bed's view of a row from the same selection rules the removal uses.
    static func make(app: InstalledApp, footprint: AppFootprint?, selection: RelatedSelection,
                     hasCompleteDiscovery: Bool, hasOtherInstallations: Bool, isRunning: Bool) -> Self {
        let lock: RootLock? = if app.isProtected {
            .protectedApp
        } else if hasOtherInstallations {
            .sharedWithCopy
        } else if !hasCompleteDiscovery {
            .discoveryIncomplete
        } else {
            nil
        }

        let items = footprint?.relatedItems ?? []
        let chosen = selection.selectedIDs
        let labels = labels(for: items)
        let roots = items.map { item in
            let availability: RootAvailability = if lock != nil {
                .locked
            } else if item.needsContainerScan {
                .unmeasured
            } else if !item.canRemove {
                .unavailable
            } else if item.requiresExplicitSelection {
                .explicitOnly
            } else {
                .selectable
            }
            return BedRoot(item: item, label: labels[item.id] ?? item.category.rawValue,
                           chosen: chosen.contains(item.id), availability: availability)
        }
        return Self(app: app, bundleUsage: footprint?.bundle, roots: roots,
                    isMeasured: footprint != nil, lock: lock, isRunning: isRunning)
    }

    /// Category names short enough for a root's label; the full path is one hover away.
    static func shortTitle(_ category: RelatedCategory) -> String {
        switch category {
        case .support: "App Support"
        case .scripts: "App Scripts"
        case .container: "Container"
        case .preferencePane: "Settings Pane"
        default: category.rawValue
        }
    }

    /// Short names that tell roots of the same category apart: four "Website Data"
    /// roots become "HTTPStorages", "HTTPStorages cookies", "Cookies" and "WebKit".
    static func labels(for items: [RelatedItem]) -> [String: String] {
        let counts = Dictionary(grouping: items, by: \.category).mapValues(\.count)
        var labels: [String: String] = [:]
        for item in items {
            guard counts[item.category, default: 0] > 1 else {
                labels[item.id] = shortTitle(item.category)
                continue
            }
            let parent = item.url.deletingLastPathComponent().lastPathComponent
            switch item.url.pathExtension.lowercased() {
            case "binarycookies" where parent != "Cookies": labels[item.id] = "\(parent) cookies"
            default: labels[item.id] = parent
            }
        }
        return labels
    }
}

/// Where everything in the bed sits. Pure geometry, so it can be tested and so
/// the drawing, the overlays and the simulation agree on every point.
struct RootBedLayout: Equatable {
    struct Band: Equatable {
        let stratum: Stratum
        let top: CGFloat
        let height: CGFloat
        var bottom: CGFloat { top + height }
    }

    struct Tip: Equatable {
        /// Where the root ends in the soil.
        let point: CGPoint
        /// The x of the vertical lane the root descends in: just left of its tip,
        /// in the gap between columns, so it never crosses another root's label.
        let laneX: CGFloat
        /// Center of the root's label, to the right of the tip.
        let tagCenter: CGPoint
        let stratum: Stratum
        /// Shallow-to-deep, then largest-first: the order roots pop out.
        let popOrder: Int
    }

    static let airHeight: CGFloat = 132
    static let iconSize: CGFloat = 64
    static let tagSize = CGSize(width: 104, height: 34)
    static let rowHeight: CGFloat = 50
    static let bandHeader: CGFloat = 26
    /// Room left of each tip for the lane that deeper roots run down.
    static let laneInset: CGFloat = 14
    static let columnSpacing: CGFloat = 124
    static let emptyBandHeight: CGFloat = 30
    static let margin: CGFloat = 12
    static let readoutHeight: CGFloat = 30
    static let binSize = CGSize(width: 30, height: 36)

    let size: CGSize
    let groundY: CGFloat
    let bands: [Band]
    let tips: [String: Tip]
    let restIconCenter: CGPoint
    let liftedIconCenter: CGPoint
    let binFrame: CGRect

    var binMouth: CGPoint { CGPoint(x: binFrame.midX, y: binFrame.minY - 14) }
    var readoutY: CGFloat { size.height - Self.readoutHeight / 2 }

    init(width: CGFloat, minHeight: CGFloat, roots: [BedRoot]) {
        let width = max(width, 240)
        let groundY = Self.airHeight
        // Columns share one grid across strata. A tip sits at a column's left edge with
        // its label to the right; roots descend in the lane left of the tip.
        let span = width - 2 * Self.margin - Self.laneInset - Self.tagSize.width - 6
        let columns = max(1, 1 + Int(span / Self.columnSpacing))
        let spacing = columns > 1 ? span / CGFloat(columns - 1) : 0
        let columnX = (0..<columns).map { Self.margin + Self.laneInset + CGFloat($0) * spacing }
        let columnOrder = Self.centerOutOrder(columns)

        var bands: [Band] = []
        var tips: [String: Tip] = [:]
        var top = groundY
        var popOrder = 0
        for stratum in Stratum.allCases {
            // Largest roots take the slots nearest the center, so the heaviest
            // ones run straight down and the small ones fan out.
            let members = roots.filter { $0.stratum == stratum }
                .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id < $1.id }
            let rows = (members.count + columns - 1) / columns
            let height = members.isEmpty ? Self.emptyBandHeight
                : Self.bandHeader + CGFloat(rows) * Self.rowHeight + 2
            bands.append(Band(stratum: stratum, top: top, height: height))

            for row in 0..<rows {
                let slice = Array(members[(row * columns)..<min(members.count, (row + 1) * columns)])
                for (rank, root) in slice.enumerated() {
                    let x = columnX[columnOrder[rank]]
                    let y = top + Self.bandHeader + CGFloat(row) * Self.rowHeight + Self.tagSize.height / 2
                        + Self.jitter(root.id).y
                    // Deeper roots run a little further left, so they pass beside the
                    // shallower tips in their column instead of through them.
                    tips[root.id] = Tip(point: CGPoint(x: x, y: y), laneX: x - 2 - CGFloat(stratum.rawValue) * 2.5,
                                        tagCenter: CGPoint(x: x + 6 + Self.tagSize.width / 2, y: y),
                                        stratum: stratum, popOrder: popOrder)
                    popOrder += 1
                }
            }
            top += height
        }

        // Any spare height goes to the deepest stratum, so "your data" is always
        // the bedrock at the bottom of the pane.
        let natural = top + Self.readoutHeight
        if minHeight > natural, let last = bands.popLast() {
            bands.append(Band(stratum: last.stratum, top: last.top, height: last.height + minHeight - natural))
        }

        self.size = CGSize(width: width, height: max(natural, minHeight))
        self.groundY = groundY
        self.bands = bands
        self.tips = tips
        self.restIconCenter = CGPoint(x: width / 2, y: groundY - Self.iconSize / 2 + 6)
        self.liftedIconCenter = CGPoint(x: width / 2, y: 10 + Self.iconSize / 2)
        self.binFrame = CGRect(x: width - Self.margin - Self.binSize.width - 4,
                               y: groundY - Self.binSize.height,
                               width: Self.binSize.width, height: Self.binSize.height)
    }

    /// Slot indices ordered from the middle outward: 5 slots → [2, 1, 3, 0, 4].
    static func centerOutOrder(_ count: Int) -> [Int] {
        guard count > 0 else { return [] }
        let middle = (count - 1) / 2
        var order = [middle]
        var step = 1
        while order.count < count {
            if middle - step >= 0 { order.append(middle - step) }
            if order.count < count, middle + step < count { order.append(middle + step) }
            step += 1
        }
        return order
    }

    /// A small, stable offset per root so the tips don't sit on a ruled grid.
    static func jitter(_ id: String) -> CGPoint {
        let hash = stableHash(id)
        return CGPoint(x: CGFloat(Int(hash % 11)) - 5, y: CGFloat(Int((hash / 11) % 5)) - 2)
    }

    /// FNV-1a. `Hasher` is seeded per process, and the bed must look the same every launch.
    static func stableHash(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    /// Root thickness at the base, on a log scale: 1.5 pt at 10 KB, about 11 pt at 1 GB.
    static func thickness(bytes: Int64) -> CGFloat {
        guard bytes > 10_000 else { return 1.5 }
        let decades = log10(Double(bytes) / 10_000)
        return CGFloat(min(11, 1.5 + decades * 1.9))
    }
}
