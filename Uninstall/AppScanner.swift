import Darwin
import Foundation
import CoreServices

struct FileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let createdSeconds: Int
    let createdNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

struct InstalledApp: Identifiable, Sendable {
    let id: String
    let url: URL
    let name: String
    let bundleIdentifier: String?
    let identity: FileIdentity
    let lastOpened: Date?
    let isProtected: Bool
    let vendorUninstaller: URL?
    var version: String? = nil
}

struct DiskUsage: Sendable {
    let bytes: Int64
    let isComplete: Bool
    var hasOnlyUnreadableChildren = false

    static let unavailable = DiskUsage(bytes: 0, isComplete: false)
}

enum RelatedCategory: String, CaseIterable, Sendable {
    case cache = "Cache"
    case logs = "Logs"
    case preferences = "Preferences"
    case support = "Application Support"
    case savedState = "Saved State"
    case webData = "Website Data"
    case scripts = "Application Scripts"
    case container = "App Container"
    case launchAgent = "Launch Agent"
    case preferencePane = "Preference Pane"
    case plugin = "Plug-in"
    case quickLook = "Quick Look"
    case diagnostics = "Diagnostics"

    var selectedByDefault: Bool {
        self == .cache || self == .logs
    }

    var note: String? {
        switch self {
        case .support, .container:
            "May contain saved data or documents."
        case .preferences:
            "Resets stored preferences."
        case .webData:
            "May include sign-in data."
        case .launchAgent:
            "May stop a background helper from launching."
        case .preferencePane, .plugin, .quickLook:
            "Removes an integration provided by this app."
        case .diagnostics:
            "May remove diagnostic and crash-report data."
        default:
            nil
        }
    }
}

struct RelatedItem: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let category: RelatedCategory
    let identity: FileIdentity?
    let usage: DiskUsage
    var needsContainerScan = false

    var canRemove: Bool {
        identity != nil && !needsContainerScan && (usage.isComplete || usage.hasOnlyUnreadableChildren)
    }

    var requiresExplicitSelection: Bool { canRemove && !usage.isComplete }
}

struct AppFootprint: Sendable {
    let bundle: DiskUsage
    let relatedItems: [RelatedItem]
    let relatedInventoryComplete: Bool

    var relatedBytes: Int64 { relatedItems.reduce(0) { $0 + $1.usage.bytes } }
    var totalBytes: Int64 { bundle.bytes + relatedBytes }
    var isComplete: Bool {
        bundle.isComplete && relatedInventoryComplete && relatedItems.allSatisfy(\.usage.isComplete)
    }

    func updatingAfterMove(_ paths: Set<String>) -> AppFootprint? {
        guard !paths.isEmpty else { return nil }
        var changed = false
        let remaining = relatedItems.compactMap { item -> RelatedItem? in
            let path = item.url.path
            if paths.contains(path) || paths.contains(where: { path.hasPrefix($0 + "/") }) {
                changed = true
                return nil
            }
            guard paths.contains(where: { $0.hasPrefix(path + "/") }) else { return item }
            // A moved descendant invalidates the ancestor's size and removal eligibility.
            changed = true
            return RelatedItem(url: item.url, category: item.category, identity: item.identity,
                               usage: .unavailable, needsContainerScan: item.needsContainerScan)
        }
        guard changed else { return nil }
        return AppFootprint(bundle: bundle, relatedItems: remaining, relatedInventoryComplete: relatedInventoryComplete)
    }
}

struct AppDiscovery: Sendable {
    let apps: [InstalledApp]
    let incompleteLocations: [URL]
}

struct AppScanner: Sendable {
    let applicationDirectories: [URL]
    let libraryDirectory: URL
    private let optionalDirectories: Set<URL>

    static var standard: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return Self(
            applicationDirectories: [
                URL(fileURLWithPath: "/Applications", isDirectory: true),
                home.appendingPathComponent("Applications", isDirectory: true),
                URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            ],
            libraryDirectory: home.appendingPathComponent("Library", isDirectory: true),
            optionalDirectories: [home.appendingPathComponent("Applications", isDirectory: true)]
        )
    }

    init(applicationDirectories: [URL], libraryDirectory: URL, optionalDirectories: Set<URL> = []) {
        self.applicationDirectories = applicationDirectories.map { $0.resolvingSymlinksInPath() }
        self.libraryDirectory = libraryDirectory.resolvingSymlinksInPath()
        self.optionalDirectories = Set(optionalDirectories.map { $0.resolvingSymlinksInPath() })
    }

    func discover() -> [InstalledApp] {
        discoverWithDiagnostics().apps
    }

    private struct Candidate: Sendable {
        let url: URL
        let readOnly: Bool
    }

    func discoverWithDiagnostics() -> AppDiscovery {
        let (candidates, incompleteLocations) = discoverCandidates()
        return inventory(candidates, inspected: candidates.map(inspect), incompleteLocations: incompleteLocations)
    }

    func discoverConcurrently() async -> AppDiscovery {
        let (candidates, incompleteLocations) = discoverCandidates()
        let inspected = await withTaskGroup(of: (Int, InstalledApp?).self) { group in
            var remaining = candidates.indices.makeIterator()
            func enqueueNext() {
                guard let index = remaining.next() else { return }
                let candidate = candidates[index]
                group.addTask { (index, Task.isCancelled ? nil : inspect(candidate)) }
            }
            for _ in 0..<min(4, candidates.count) { enqueueNext() }
            var inspected = [InstalledApp?](repeating: nil, count: candidates.count)
            for await (index, app) in group {
                if Task.isCancelled { break }
                inspected[index] = app
                enqueueNext()
            }
            return inspected
        }
        return inventory(candidates, inspected: inspected, incompleteLocations: incompleteLocations)
    }

    private func inspect(_ candidate: Candidate) -> InstalledApp? {
        makeApp(at: candidate.url, readOnly: candidate.readOnly)
    }

    private func inventory(_ candidates: [Candidate], inspected: [InstalledApp?],
                           incompleteLocations: [URL]) -> AppDiscovery {
        var failures = incompleteLocations
        var seen = Set<String>()
        var apps: [InstalledApp] = []
        for (candidate, app) in zip(candidates, inspected) {
            if let app {
                if seen.insert(app.id).inserted { apps.append(app) }
            } else {
                failures.append(candidate.url)
            }
        }
        var seenFailures = Set<URL>()
        return AppDiscovery(apps: apps, incompleteLocations: failures.filter { seenFailures.insert($0).inserted })
    }

    private func discoverCandidates() -> ([Candidate], [URL]) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .volumeIsReadOnlyKey]
        var seen = Set<URL>()
        var candidates: [Candidate] = []
        var incompleteLocations: [URL] = []

        for directory in applicationDirectories {
            if Task.isCancelled { break }
            var info = stat()
            if lstat(directory.path, &info) != 0 {
                if errno != ENOENT || !optionalDirectories.contains(directory) { incompleteLocations.append(directory) }
                continue
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                incompleteLocations.append(directory)
                continue
            }
            guard let contents = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { url, _ in
                    incompleteLocations.append(url)
                    return true
                }
            ) else {
                incompleteLocations.append(directory)
                continue
            }

            for case let url as URL in contents {
                if Task.isCancelled { return (candidates, incompleteLocations) }
                guard let values = try? url.resourceValues(forKeys: keys) else {
                    incompleteLocations.append(url)
                    continue
                }
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                if url.pathExtension.lowercased() == "app" {
                    contents.skipDescendants()
                    if seen.insert(url).inserted {
                        candidates.append(Candidate(url: url, readOnly: values.volumeIsReadOnly == true))
                    }
                }
            }
        }
        return (candidates, incompleteLocations)
    }

    func measure(_ app: InstalledApp, includingContainers: Bool = false) -> AppFootprint {
        var sizes = DiskMeasurement()
        let bundle = sizes.measure(at: app.url)
        guard !app.isProtected, let identifier = app.bundleIdentifier, Self.isPathComponent(identifier) else {
            return AppFootprint(bundle: bundle, relatedItems: [], relatedInventoryComplete: true)
        }

        var candidates: [(path: String, category: RelatedCategory)] = [
            ("Caches/\(identifier)", .cache),
            ("Logs/\(identifier)", .logs),
            ("Preferences/\(identifier).plist", .preferences),
            ("Preferences/\(identifier)", .preferences),
            ("Application Support/\(identifier)", .support),
            ("Saved Application State/\(identifier).savedState", .savedState),
            ("HTTPStorages/\(identifier)", .webData),
            ("HTTPStorages/\(identifier).binarycookies", .webData),
            ("Cookies/\(identifier).binarycookies", .webData),
            ("WebKit/\(identifier)", .webData),
            ("Application Scripts/\(identifier)", .scripts),
            ("Application Scripts/\(identifier).plist", .scripts),
            ("LaunchAgents/\(identifier).plist", .launchAgent),
            ("PreferencePanes/\(identifier)", .preferencePane),
            ("PreferencePanes/\(identifier).prefPane", .preferencePane),
            ("Internet Plug-Ins/\(identifier)", .plugin),
            ("Internet Plug-Ins/\(identifier).plugin", .plugin),
            ("QuickLook/\(identifier).qlgenerator", .quickLook),
            ("Application Support/CrashReporter/\(identifier)", .diagnostics),
            ("Containers/\(identifier)", .container),
        ]

        let byHost = libraryDirectory.appendingPathComponent("Preferences/ByHost", isDirectory: true)
        var relatedInventoryComplete = true
        if Self.isDirectPath(byHost) {
            do {
                let names = try FileManager.default.contentsOfDirectory(atPath: byHost.path)
                let prefix = identifier + "."
                for file in names.sorted() where file.hasPrefix(prefix) && file.hasSuffix(".plist") {
                    let host = file.dropFirst(prefix.count).dropLast(".plist".count)
                    if UUID(uuidString: String(host)) != nil {
                        candidates.append(("Preferences/ByHost/\(file)", .preferences))
                    }
                }
            } catch let error as CocoaError {
                relatedInventoryComplete = error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
            } catch {
                relatedInventoryComplete = false
            }
        }

        var relatedItems: [RelatedItem] = []
        for candidate in candidates {
            if Task.isCancelled { break }
            let url = libraryDirectory.appendingPathComponent(candidate.path)
            guard Self.isDirectPath(url) else { continue }

            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno != ENOENT {
                    relatedInventoryComplete = false
                    relatedItems.append(RelatedItem(url: url, category: candidate.category,
                                                    identity: nil, usage: .unavailable))
                }
                continue
            }
            let type = info.st_mode & mode_t(S_IFMT)
            guard type == mode_t(S_IFDIR) || type == mode_t(S_IFREG) else { continue }
            if candidate.category == .container && !includingContainers {
                relatedItems.append(RelatedItem(url: url, category: .container, identity: nil,
                                                usage: .unavailable, needsContainerScan: true))
                continue
            }
            relatedItems.append(RelatedItem(url: url, category: candidate.category,
                                            identity: FileIdentity(info), usage: sizes.measure(at: url)))
        }

        return AppFootprint(bundle: bundle, relatedItems: relatedItems,
                            relatedInventoryComplete: relatedInventoryComplete)
    }

    static func isDirectPath(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path
    }

    static func fileIdentity(at url: URL) -> FileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) != mode_t(S_IFLNK) else {
            return nil
        }
        return FileIdentity(info)
    }

    private static func isPathComponent(_ identifier: String) -> Bool {
        !identifier.isEmpty && identifier != "." && identifier != ".."
            && !identifier.contains("/") && !identifier.contains("\0")
    }

    private func makeApp(at url: URL, readOnly: Bool) -> InstalledApp? {
        guard Self.isDirectPath(url), let identity = Self.fileIdentity(at: url),
              let bundle = Bundle(url: url),
              let info = bundle.infoDictionary, !info.isEmpty
        else { return nil }

        let name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleDisplayName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let metadata = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL)
        let lastOpened = metadata.flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
        let path = url.resolvingSymlinksInPath().path
        let isSelf = path == Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let isProtected = readOnly || url.path.hasPrefix("/System/") || isSelf

        let version = (bundle.localizedInfoDictionary?["CFBundleShortVersionString"] as? String)
            ?? (info["CFBundleShortVersionString"] as? String)
        return InstalledApp(id: path, url: url, name: name, bundleIdentifier: bundle.bundleIdentifier,
                            identity: identity, lastOpened: lastOpened, isProtected: isProtected,
                            vendorUninstaller: isProtected ? nil : vendorUninstaller(for: url, named: name),
                            version: version?.isEmpty == false ? version : nil)
    }

    private func vendorUninstaller(for appURL: URL, named name: String) -> URL? {
        let parent = appURL.deletingLastPathComponent()
        let stem = appURL.deletingPathExtension().lastPathComponent
        var names = ["Uninstall \(stem)", "\(stem) Uninstaller"]
        if name != stem && !name.contains("/") {
            names += ["Uninstall \(name)", "\(name) Uninstaller"]
        }
        if parent.lastPathComponent == stem || parent.lastPathComponent == name {
            names += ["Uninstall", "Uninstaller"]
        }
        if let sibling = names.lazy.map({ parent.appendingPathComponent($0).appendingPathExtension("app") })
            .first(where: { Self.isValidUninstaller($0, excluding: appURL) }) {
            return sibling
        }
        // Some vendors ship the uninstaller inside the app bundle.
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: contents.path) else { return nil }
        return entries.sorted().lazy
            .filter { $0.lowercased().contains("uninstall") && $0.hasSuffix(".app") }
            .map { contents.appendingPathComponent($0) }
            .first { Self.isValidUninstaller($0, excluding: appURL) }
    }

    // Deliberately avoids Bundle(url:) — discovery may resolve the same path
    // concurrently as a candidate, and concurrent Bundle inits race in Launch Services.
    private static func isValidUninstaller(_ url: URL, excluding appURL: URL) -> Bool {
        guard url.path != appURL.path, isDirectPath(url), fileIdentity(at: url) != nil else { return false }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = FileManager.default.contents(atPath: plist.path),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] is String
        else { return false }
        return true
    }
}

private struct DiskMeasurement {
    private struct HardLink: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private var countedHardLinks = Set<HardLink>()

    mutating func measure(at url: URL) -> DiskUsage {
        var root = stat()
        guard lstat(url.path, &root) == 0 else { return .unavailable }
        let type = root.st_mode & mode_t(S_IFMT)
        if type == mode_t(S_IFREG) {
            return DiskUsage(bytes: measureFile(root), isComplete: true)
        }
        guard type == mode_t(S_IFDIR) else { return .unavailable }

        var complete = true
        var hasOtherFailure = false
        guard let contents = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: nil, options: [],
            errorHandler: { failedURL, error in
                complete = false
                let error = error as NSError
                let isPermissionError = (error.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(error.code))
                    || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoPermission.rawValue)
                if failedURL.path == url.path || !isPermissionError { hasOtherFailure = true }
                return true
            }
        ) else { return .unavailable }

        var bytes: Int64 = 0
        for case let child as URL in contents {
            if Task.isCancelled { return DiskUsage(bytes: bytes, isComplete: false) }
            var info = stat()
            guard lstat(child.path, &info) == 0 else {
                complete = false
                if errno != EACCES && errno != EPERM { hasOtherFailure = true }
                continue
            }
            let childType = info.st_mode & mode_t(S_IFMT)
            if info.st_dev != root.st_dev {
                if childType == mode_t(S_IFDIR) { contents.skipDescendants() }
                complete = false
                hasOtherFailure = true
            } else if childType == mode_t(S_IFREG) {
                bytes += measureFile(info)
            }
        }
        return DiskUsage(bytes: bytes, isComplete: complete, hasOnlyUnreadableChildren: !complete && !hasOtherFailure)
    }

    private mutating func measureFile(_ info: stat) -> Int64 {
        if info.st_nlink > 1 && !countedHardLinks.insert(HardLink(device: info.st_dev, inode: info.st_ino)).inserted {
            return 0
        }
        return Int64(info.st_blocks) * 512
    }
}
