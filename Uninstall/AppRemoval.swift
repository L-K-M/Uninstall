import Foundation

struct RemovalPlan: Identifiable, Sendable {
    let id = UUID()
    let app: InstalledApp
    let relatedItems: [RelatedItem]
    /// The app bundle's measured size, so the confirmation can show a total.
    let bundleUsage: DiskUsage?

    init(app: InstalledApp, relatedItems: [RelatedItem], bundleUsage: DiskUsage? = nil) {
        self.app = app
        self.relatedItems = relatedItems
        self.bundleUsage = bundleUsage
    }

    var selectedUsage: DiskUsage? {
        guard let bundleUsage else { return nil }
        return DiskUsage(bytes: bundleUsage.bytes + relatedItems.reduce(0) { $0 + $1.usage.bytes },
                         isComplete: bundleUsage.isComplete && relatedItems.allSatisfy(\.usage.isComplete))
    }
}

struct RemovalBatch: Identifiable {
    let id = UUID()
    let plans: [RemovalPlan]

    var paths: [String] {
        plans.flatMap { plan in [plan.app.url.path] + plan.relatedItems.map(\.url.path) }
    }

    var totalUsage: DiskUsage? {
        let usages = plans.compactMap(\.selectedUsage)
        guard usages.count == plans.count else { return nil }
        return DiskUsage(bytes: usages.reduce(0) { $0 + $1.bytes },
                         isComplete: usages.allSatisfy(\.isComplete))
    }

    var hasOverlappingPaths: Bool {
        let paths = paths.sorted()
        if Set(paths).count != paths.count { return true }
        let targets = Set(paths)
        for path in paths {
            var parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            while parent.path != "/" && !parent.path.isEmpty {
                if targets.contains(parent.path) { return true }
                parent.deleteLastPathComponent()
            }
        }
        return false
    }
}

/// One item that reached the Trash, and where it landed.
struct MovedItem: Sendable {
    let original: URL
    let trash: URL?
    var recovery: TrashRecoveryRecord?
}

struct RemovalResult: Sendable {
    let moved: [URL]
    let problems: [String]
    var wasCancelled = false
    /// Where each moved item ended up, so the receipt can point at the result
    /// rather than at a path that no longer exists.
    var trashed: [MovedItem] = []
}

struct BatchRemovalResult {
    var attempted: [(RemovalPlan, RemovalResult)] = []
    var problems: [String] = []
    var wasCancelled = false
}

enum AppRemoval {
    static func verificationProblem(_ plan: RemovalPlan) -> String? {
        let app = plan.app
        if app.isProtected { return "\(app.name) is protected." }
        guard isUnchanged(app.url, identity: app.identity) else { return changedMessage(app.url) }

        for file in plan.relatedItems {
            guard let identity = file.identity, file.canRemove else {
                return "\(file.url.path) could not be verified. Scan again before removing it."
            }
            guard isUnchanged(file.url, identity: identity) else { return changedMessage(file.url) }
        }
        return nil
    }

    @MainActor
    static func runBatch(
        _ plans: [RemovalPlan],
        isInUse: (RemovalPlan) -> Bool,
        execute: (RemovalPlan) async -> RemovalResult = performInBackground
    ) async -> BatchRemovalResult {
        let batch = RemovalBatch(plans: plans)
        guard !batch.hasOverlappingPaths else {
            return BatchRemovalResult(problems: ["Some selected paths overlap. Review them separately."])
        }
        let initialProblem = await Task.detached {
            plans.lazy.compactMap(verificationProblem).first
        }.value
        if let initialProblem { return BatchRemovalResult(problems: [initialProblem]) }

        var batchResult = BatchRemovalResult()
        for plan in plans {
            if isInUse(plan) {
                batchResult.problems.append("\(plan.app.name) or another copy started running.")
                break
            }
            let result = await execute(plan)
            batchResult.attempted.append((plan, result))
            batchResult.problems.append(contentsOf: result.problems)
            if result.wasCancelled || !result.problems.isEmpty {
                batchResult.wasCancelled = result.wasCancelled
                break
            }
        }
        return batchResult
    }

    static func performInBackground(_ plan: RemovalPlan) async -> RemovalResult {
        await Task.detached { perform(plan) }.value
    }

    static func perform(
        _ plan: RemovalPlan,
        moveWithAuthorization: (InstalledApp) throws -> URL? = AdministratorTrash.move,
        moveToTrash: (URL) throws -> URL? = { url in
            var destination: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
            return destination as URL?
        }
    ) -> RemovalResult {
        let app = plan.app
        if let problem = verificationProblem(plan) {
            return RemovalResult(moved: [], problems: [problem])
        }
        let related = plan.relatedItems.compactMap { file in file.identity.map { (url: file.url, identity: $0) } }
        let items = [(url: app.url, identity: app.identity)] + related

        var moved: [URL] = []
        var problems: [String] = []
        var trashed: [MovedItem] = []
        for item in items {
            guard isUnchanged(item.url, identity: item.identity) else {
                problems.append(changedMessage(item.url))
                break
            }

            let original = TrashRecovery.capture(item.url, identity: item.identity)
            do {
                let destination: URL?
                do {
                    destination = try moveToTrash(item.url)
                } catch where item.url == app.url && isPermissionError(error) {
                    guard isUnchanged(item.url, identity: item.identity) else {
                        return RemovalResult(moved: [], problems: [changedMessage(item.url)])
                    }
                    destination = try moveWithAuthorization(app)
                }
                let recovery = original.flatMap { TrashRecovery.record($0, trash: destination) }
                trashed.append(MovedItem(original: item.url, trash: destination, recovery: recovery))
                moved.append(item.url)
            } catch {
                if (error as NSError).domain == NSCocoaErrorDomain,
                   (error as NSError).code == CocoaError.userCancelled.rawValue {
                    return RemovalResult(moved: moved, problems: problems, wasCancelled: true, trashed: trashed)
                }
                problems.append("\(item.url.path)\n\(error.localizedDescription)")
                if moved.isEmpty { break }
            }
        }

        return RemovalResult(moved: moved, problems: problems, trashed: trashed)
    }

    private static func isUnchanged(_ url: URL, identity: FileIdentity) -> Bool {
        AppScanner.isDirectPath(url) && AppScanner.fileIdentity(at: url) == identity
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSCocoaErrorDomain:
            return error.code == CocoaError.fileWriteNoPermission.rawValue
                || error.code == CocoaError.fileReadNoPermission.rawValue
        case NSPOSIXErrorDomain:
            return error.code == Int(EACCES) || error.code == Int(EPERM)
        default:
            return false
        }
    }

    private static func changedMessage(_ url: URL) -> String {
        "\(url.path) changed after the scan. Scan again before removing it."
    }
}
