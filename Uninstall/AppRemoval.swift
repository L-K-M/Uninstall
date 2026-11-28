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
    var moved: [URL]
    var problems: [String]
    var wasCancelled = false
    var requiresAuthorization = false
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
        prepare: (RemovalPlan) async -> String? = { _ in nil },
        execute: (RemovalPlan) async -> RemovalResult = performInBackground,
        authorize: ([RemovalPlan]) async -> BatchRemovalResult = performAuthorizedInBackground
    ) async -> BatchRemovalResult {
        guard !RemovalBatch(plans: plans).hasOverlappingPaths else {
            return BatchRemovalResult(problems: ["Some selected paths overlap. Review them separately."])
        }
        if let problem = await verifyPlans(plans) { return BatchRemovalResult(problems: [problem]) }
        for plan in plans {
            if let problem = await prepare(plan) { return BatchRemovalResult(problems: [problem]) }
        }
        if let problem = await verifyPlans(plans) { return BatchRemovalResult(problems: [problem]) }
        if let active = plans.first(where: isInUse) {
            return BatchRemovalResult(problems: [inUseMessage(active)])
        }

        var batchResult = BatchRemovalResult()
        var needsAuthorization: [RemovalPlan] = []
        // Ordinary moves identify which bundles actually need administrator access.
        for plan in plans {
            if isInUse(plan) {
                batchResult.problems.append(inUseMessage(plan))
                return batchResult
            }
            let result = await execute(plan)
            if result.requiresAuthorization {
                needsAuthorization.append(plan)
                continue
            }
            batchResult.attempted.append((plan, result))
            batchResult.problems.append(contentsOf: result.problems)
            if result.wasCancelled || !result.problems.isEmpty {
                batchResult.wasCancelled = result.wasCancelled
                return batchResult
            }
        }
        guard !needsAuthorization.isEmpty else { return batchResult }
        if let active = needsAuthorization.first(where: isInUse) {
            batchResult.problems.append(inUseMessage(active))
            return batchResult
        }
        let authorized = await authorize(needsAuthorization)
        batchResult.attempted.append(contentsOf: authorized.attempted)
        batchResult.problems.append(contentsOf: authorized.problems)
        batchResult.wasCancelled = authorized.wasCancelled
        return batchResult
    }

    private static func inUseMessage(_ plan: RemovalPlan) -> String {
        "\(plan.app.name) or another copy is still running."
    }

    private static func verifyPlans(_ plans: [RemovalPlan]) async -> String? {
        await Task.detached { plans.lazy.compactMap(verificationProblem).first }.value
    }

    static func performInBackground(_ plan: RemovalPlan) async -> RemovalResult {
        await Task.detached { perform(plan) }.value
    }

    private static func performAuthorizedInBackground(_ plans: [RemovalPlan]) async -> BatchRemovalResult {
        await Task.detached { performAuthorized(plans) }.value
    }

    static func perform(
        _ plan: RemovalPlan,
        moveToTrash: (URL) throws -> URL? = trash
    ) -> RemovalResult {
        if let problem = verificationProblem(plan) {
            return RemovalResult(moved: [], problems: [problem])
        }
        let app = plan.app
        let items = [(url: app.url, identity: app.identity)] + relatedPaths(plan)
        return moveItems(items, bundle: app.url, moveToTrash: moveToTrash)
    }

    static func performAuthorized(
        _ plans: [RemovalPlan],
        moveWithAuthorization: ([RemovalPlan]) throws -> (destinations: [URL], problem: String?) = AdministratorTrash.move,
        moveToTrash: (URL) throws -> URL? = trash
    ) -> BatchRemovalResult {
        if let problem = plans.lazy.compactMap(verificationProblem).first {
            return BatchRemovalResult(problems: [problem])
        }
        let originals = plans.map { TrashRecovery.capture($0.app.url, identity: $0.app.identity) }
        let destinations: [URL]
        var batchResult = BatchRemovalResult()
        do {
            let report = try moveWithAuthorization(plans)
            guard report.destinations.count <= plans.count,
                  report.problem != nil || report.destinations.count == plans.count else {
                return BatchRemovalResult(problems: ["macOS returned an unexpected move result. Scan again to update the app list."])
            }
            destinations = report.destinations
            if let problem = report.problem { batchResult.problems.append(problem) }
        } catch {
            return isCancellation(error)
                ? BatchRemovalResult(wasCancelled: true)
                : BatchRemovalResult(problems: [error.localizedDescription])
        }

        // The authorized command only moves bundles. Related files use the user's
        // permissions, and further moves stop if the command reported a failure.
        for (index, destination) in destinations.enumerated() {
            let plan = plans[index]
            let original = plan.app.url
            let recovery = originals[index].flatMap { TrashRecovery.record($0, trash: destination) }
            let bundle = MovedItem(original: original, trash: destination, recovery: recovery)
            var result = RemovalResult(moved: [original], problems: [], trashed: [bundle])
            if batchResult.problems.isEmpty, !batchResult.wasCancelled {
                let related = moveItems(relatedPaths(plan), moveToTrash: moveToTrash)
                result.moved.append(contentsOf: related.moved)
                result.trashed.append(contentsOf: related.trashed)
                result.problems = related.problems
                result.wasCancelled = related.wasCancelled
                batchResult.problems.append(contentsOf: related.problems)
                batchResult.wasCancelled = related.wasCancelled
            }
            batchResult.attempted.append((plan, result))
        }
        return batchResult
    }

    private static func relatedPaths(_ plan: RemovalPlan) -> [(url: URL, identity: FileIdentity)] {
        plan.relatedItems.compactMap { file in file.identity.map { (file.url, $0) } }
    }

    private static func trash(_ url: URL) throws -> URL? {
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }

    private static func moveItems(
        _ items: [(url: URL, identity: FileIdentity)],
        bundle: URL? = nil,
        moveToTrash: (URL) throws -> URL?
    ) -> RemovalResult {
        var result = RemovalResult(moved: [], problems: [])
        for (url, identity) in items {
            guard isUnchanged(url, identity: identity) else {
                result.problems.append(changedMessage(url))
                break
            }

            let original = TrashRecovery.capture(url, identity: identity)
            do {
                let destination = try moveToTrash(url)
                let recovery = original.flatMap { TrashRecovery.record($0, trash: destination) }
                result.trashed.append(MovedItem(original: url, trash: destination, recovery: recovery))
                result.moved.append(url)
            } catch where url == bundle && isPermissionError(error) {
                result.requiresAuthorization = true
                break
            } catch {
                if isCancellation(error) {
                    result.wasCancelled = true
                    break
                }
                result.problems.append("\(url.path)\n\(error.localizedDescription)")
                if url == bundle { break }
            }
        }
        return result
    }

    private static func isCancellation(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain && error.code == CocoaError.userCancelled.rawValue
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
