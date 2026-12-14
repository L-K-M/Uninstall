import CoreGraphics
import Foundation

/// How the app list is shown: the sortable table, or the Forgotten wall of tiles.
enum AppLens: String, CaseIterable, Identifiable {
    case list
    case wall

    static let preferenceKey = "appLens"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .list: "List"
        case .wall: "Forgotten"
        }
    }

    var menuTitle: String {
        switch self {
        case .list: "as List"
        case .wall: "as Forgotten Wall"
        }
    }

    var systemImage: String {
        switch self {
        case .list: "list.bullet"
        case .wall: "square.grid.3x3.square"
        }
    }
}

/// How long an app has gone unopened, drawn as dust.
///
/// Dust is a reading, not decoration: its depth comes straight from the
/// last-opened date the list shows. An app with no known date gets no dust, so
/// the wall never invents neglect, and a running app is always clean.
enum Dust {
    /// The average Gregorian month.
    static let month: TimeInterval = 30.436_875 * 86_400
    /// Dust starts settling after one month...
    static let onsetMonths = 1.0
    /// ...and is as thick as it gets at two years.
    static let fullMonths = 24.0

    /// 0 for an app opened within a month (or running now), rising to 1 at two
    /// years, on a log scale so that six months already reads as dusty (0.56).
    /// Nil when the last-opened date is unknown.
    static func level(lastOpened: Date?, isRunning: Bool, now: Date) -> Double? {
        if isRunning { return 0 }
        guard let lastOpened else { return nil }
        let months = now.timeIntervalSince(lastOpened) / month
        guard months > onsetMonths else { return 0 }
        return min(1, log(months) / log(fullMonths))
    }

    /// "2 days ago", "5 weeks ago", "14 months ago", "3 years ago".
    static func ageLabel(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 604_800 else { return lastOpenedLabel(date, now: now) }
        let months = calendar.dateComponents([.month], from: date, to: now).month ?? 0
        if months < 2 { return count(Int(seconds / 604_800), "week") }
        if months < 24 { return count(months, "month") }
        return count(months / 12, "year")
    }

    /// The readout for one app: "Last opened 14 months ago".
    static func readout(lastOpened: Date?, isRunning: Bool, now: Date) -> String {
        if isRunning { return "Running now" }
        guard let lastOpened else { return "Last opened date unknown" }
        return "Last opened \(ageLabel(lastOpened, now: now))"
    }

    /// A tile's edge in points. Its area grows with the square root of the
    /// app's footprint: a 40 pt chip at 2 MB or less, a 200 pt slab from
    /// 1.25 GB up. An app still being measured gets a placeholder size.
    static func side(bytes: Int64?) -> CGFloat {
        guard let bytes else { return 56 }
        let ratio = max(1, Double(bytes) / 2_000_000)
        return CGFloat(min(200, 40 * pow(ratio, 0.25)))
    }

    private static func count(_ value: Int, _ unit: String) -> String {
        let value = max(1, value)
        return "\(value) \(unit)\(value == 1 ? "" : "s") ago"
    }
}

/// Where each tile sits on the Forgotten wall.
///
/// Tiles flow in the list's sort order, left to right and top to bottom, so
/// every sort the table offers still holds on the wall. Each row is centred,
/// and its gaps widen by up to 8 pt to take up slack. Pure geometry, so the
/// drawing, the broom and keyboard navigation agree on every point.
struct DustWallLayout: Equatable {
    struct Tile: Equatable, Identifiable {
        let id: String
        let frame: CGRect
        let row: Int
    }

    enum Move {
        case left, right, up, down
    }

    static let spacing: CGFloat = 10
    static let inset: CGFloat = 14
    static let maxExtraSpacing: CGFloat = 8

    let tiles: [Tile]
    let size: CGSize
    private let rows: [[Int]]
    private let indexByID: [String: Int]

    init(width: CGFloat, items: [(id: String, side: CGFloat)]) {
        let available = max(width - 2 * Self.inset, 40)
        var rows: [[(id: String, side: CGFloat)]] = []
        var current: [(id: String, side: CGFloat)] = []
        var used: CGFloat = 0
        for item in items {
            let side = min(item.side, available)
            let needed = current.isEmpty ? side : used + Self.spacing + side
            if !current.isEmpty, needed > available {
                rows.append(current)
                current = [(item.id, side)]
                used = side
            } else {
                current.append((item.id, side))
                used = needed
            }
        }
        if !current.isEmpty { rows.append(current) }

        var tiles: [Tile] = []
        var rowIndices: [[Int]] = []
        var y = Self.inset
        for (rowIndex, row) in rows.enumerated() {
            let height = row.map(\.side).max() ?? 0
            let natural = row.reduce(0) { $0 + $1.side } + Self.spacing * CGFloat(row.count - 1)
            let extra = row.count > 1 ? min(Self.maxExtraSpacing, (available - natural) / CGFloat(row.count - 1)) : 0
            let rowWidth = natural + extra * CGFloat(row.count - 1)
            var x = Self.inset + (available - rowWidth) / 2
            var indices: [Int] = []
            for item in row {
                indices.append(tiles.count)
                tiles.append(Tile(id: item.id, frame: CGRect(x: x, y: y + (height - item.side) / 2,
                                                            width: item.side, height: item.side), row: rowIndex))
                x += item.side + Self.spacing + extra
            }
            rowIndices.append(indices)
            y += height + Self.spacing
        }

        self.tiles = tiles
        self.rows = rowIndices
        self.indexByID = Dictionary(tiles.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.size = CGSize(width: width, height: tiles.isEmpty ? 2 * Self.inset : y - Self.spacing + Self.inset)
    }

    static func == (left: Self, right: Self) -> Bool {
        left.tiles == right.tiles && left.size == right.size
    }

    func frame(of id: String) -> CGRect? {
        indexByID[id].map { tiles[$0].frame }
    }

    /// The tile an arrow key moves to: left and right step through the sort
    /// order, up and down go to the nearest tile in the row above or below.
    /// With nothing selected, any arrow starts at the first tile. Nil means
    /// there is nowhere to go.
    func neighbor(of id: String?, _ move: Move) -> String? {
        guard let first = tiles.first else { return nil }
        guard let id, let index = indexByID[id] else { return first.id }
        switch move {
        case .left:
            return index > 0 ? tiles[index - 1].id : nil
        case .right:
            return index + 1 < tiles.count ? tiles[index + 1].id : nil
        case .up, .down:
            let row = tiles[index].row + (move == .up ? -1 : 1)
            guard rows.indices.contains(row) else { return nil }
            let x = tiles[index].frame.midX
            return rows[row].min { abs(tiles[$0].frame.midX - x) < abs(tiles[$1].frame.midX - x) }.map { tiles[$0].id }
        }
    }

    /// The tiles a broom of the given radius touches on its way from `start`
    /// to `end`, in the order it reaches them.
    func tilesSwept(from start: CGPoint, to end: CGPoint, radius: CGFloat) -> [String] {
        let bounds = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                            width: abs(end.x - start.x), height: abs(end.y - start.y))
            .insetBy(dx: -radius, dy: -radius)
        let nearby = tiles.filter { $0.frame.intersects(bounds) }
        guard !nearby.isEmpty else { return [] }
        // Sampling every 3 pt is finer than the smallest gap between tiles.
        let steps = max(1, Int((hypot(end.x - start.x, end.y - start.y) / 3).rounded(.up)))
        var reached: [String] = []
        var seen = Set<String>()
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            for tile in nearby where !seen.contains(tile.id) && Self.distance(from: point, to: tile.frame) <= radius {
                seen.insert(tile.id)
                reached.append(tile.id)
            }
        }
        return reached
    }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

/// What the broom does to each tile it reaches.
///
/// Dusty apps slide into the pan. An app opened within the last month resists
/// the first pass with a small bounce and goes in on a second pass within four
/// seconds, so a careless stroke never sweeps up something in daily use. Apps
/// that are part of macOS never go in.
struct DustSweep {
    enum Kind: Equatable {
        case dusty
        case clean
        case protected
    }

    enum Outcome: Equatable {
        case collected
        case resisted
        case refused
        case alreadyInPan
    }

    struct Reached: Equatable {
        let id: String
        let outcome: Outcome
    }

    static let secondSweepWindow: TimeInterval = 4

    private(set) var touching: Set<String> = []
    private var resisted: [String: TimeInterval] = [:]

    /// Moves the broom. `touched` lists the tiles under it now, in the order it
    /// reached them; a tile counts as reached again only after the broom has
    /// left it.
    mutating func advance(touched: [String], kind: (String) -> Kind, inPan: (String) -> Bool,
                          now: TimeInterval) -> [Reached] {
        var reached: [Reached] = []
        for id in touched where !touching.contains(id) {
            reached.append(Reached(id: id, outcome: outcome(for: id, kind: kind(id), inPan: inPan(id), now: now)))
        }
        touching = Set(touched)
        return reached
    }

    /// The broom lifted. Resistance is remembered, so a second stroke still counts.
    mutating func lift() {
        touching = []
    }

    /// What the readout says the first time an app resists, with the reason it
    /// counts as recently used.
    static func resistanceNote(name: String, level: Double?, isRunning: Bool) -> String {
        let reason = if isRunning {
            "is running"
        } else if level == nil {
            "has no known last-opened date"
        } else {
            "was opened in the last month"
        }
        return "\(name) \(reason). Sweep it again within a few seconds to add it."
    }

    private mutating func outcome(for id: String, kind: Kind, inPan: Bool, now: TimeInterval) -> Outcome {
        if inPan { return .alreadyInPan }
        switch kind {
        case .protected:
            return .refused
        case .dusty:
            return .collected
        case .clean:
            if let first = resisted[id], now - first <= Self.secondSweepWindow {
                resisted[id] = nil
                return .collected
            }
            resisted[id] = now
            return .resisted
        }
    }
}
