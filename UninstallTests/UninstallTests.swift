import AppKit
import Foundation
import SwiftUI
@testable import Uninstall
import XCTest

final class UninstallTests: XCTestCase {
    private var root: URL!
    private var apps: URL { root.appendingPathComponent("Applications", isDirectory: true) }
    private var library: URL { root.appendingPathComponent("Library", isDirectory: true) }
    private var scanner: AppScanner { AppScanner(applicationDirectories: [apps], libraryDirectory: library) }
    private let identifier = "ch.lkmc.Uninstall.fixture"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    @MainActor
    func testAppModelDoesNotScanHostWhenRunningTests() {
        let model = AppModel()
        model.start()

        XCTAssertFalse(model.isScanning)
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testDiscoversAppsInFoldersWithoutFollowingSymlinksOrEmbeddedApps() throws {
        let editor = try makeApp(relativePath: "Vendor/Editor.app")
        try makeApp(relativePath: "Vendor/Editor.app/Contents/Helpers/Embedded.app")
        try makeApp(relativePath: "../Outside/Other.app")
        let link = apps.appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Outside"))

        let installed = scanner.discover()
        XCTAssertEqual(installed.map { $0.url.resolvingSymlinksInPath().path }, [editor.resolvingSymlinksInPath().path])
        XCTAssertEqual(installed.first?.bundleIdentifier, identifier)
    }

    func testMeasuresExactMatchesAndSkipsSharedFilesAndSymlinks() throws {
        let editor = try makeApp(relativePath: "Editor.app")
        let appData = editor.appendingPathComponent("Contents/Resources/data")
        try makeFile(at: appData)
        let cache = library.appendingPathComponent("Caches/\(identifier)")
        try makeFile(at: cache.appendingPathComponent("data"))
        let preferences = library.appendingPathComponent("Preferences/\(identifier).plist")
        try makeFile(at: preferences)
        let hostPreferences = library.appendingPathComponent("Preferences/ByHost/\(identifier).\(UUID().uuidString).plist")
        try makeFile(at: hostPreferences)
        try makeFile(at: library.appendingPathComponent("Preferences/\(identifier)Other.plist"))
        try makeFile(at: library.appendingPathComponent("Group Containers/\(identifier)/shared"))
        let outside = root.appendingPathComponent("Outside")
        try makeFile(at: outside.appendingPathComponent("data"))
        try FileManager.default.createSymbolicLink(at: cache.appendingPathComponent("linked"), withDestinationURL: outside)
        let support = library.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: support.appendingPathComponent(identifier), withDestinationURL: outside)

        let app = try XCTUnwrap(scanner.discover().first)
        let footprint = scanner.measure(app)
        XCTAssertTrue(footprint.isComplete)
        XCTAssertEqual(Set(footprint.relatedItems.map(\.url.path)), Set([cache.path, preferences.path, hostPreferences.path]))
        XCTAssertEqual(footprint.bundle.bytes, try allocatedBytes(appData) + allocatedBytes(editor.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(footprint.relatedBytes, try allocatedBytes(cache.appendingPathComponent("data"))
            + allocatedBytes(preferences) + allocatedBytes(hostPreferences))
        XCTAssertEqual(footprint.totalBytes, footprint.bundle.bytes + footprint.relatedBytes)
    }

    func testAppOnlyMovesJustTheBundleToTrash() throws {
        try makeApp(relativePath: "Editor.app")
        let preferences = library.appendingPathComponent("Preferences/\(identifier).plist")
        try makeFile(at: preferences)
        let app = try XCTUnwrap(scanner.discover().first)
        var trashURL: NSURL?
        defer {
            if let trashURL { try? FileManager.default.removeItem(at: trashURL as URL) }
        }

        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: [], bundleUsage: scanner.measure(app).bundle), moveToTrash: { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashURL)
            return trashURL as URL? ?? url
        })

        XCTAssertEqual(result.moved.map(\.path), [app.url.path])
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: preferences.path))
        XCTAssertNotNil(trashURL)
    }

    func testAppContainersAreMeasuredOnlyOnRequest() throws {
        try makeApp(relativePath: "Editor.app")
        let containerFile = library.appendingPathComponent("Containers/\(identifier)/Data/Library/Cache")
        try makeFile(at: containerFile)
        let app = try XCTUnwrap(scanner.discover().first)

        let standard = scanner.measure(app)
        let deferred = try XCTUnwrap(standard.relatedItems.first)
        XCTAssertFalse(standard.isComplete)
        XCTAssertTrue(deferred.needsContainerScan)
        XCTAssertFalse(deferred.canRemove)

        let full = scanner.measure(app, includingContainers: true)
        let measured = try XCTUnwrap(full.relatedItems.first)
        XCTAssertTrue(full.isComplete)
        XCTAssertFalse(measured.needsContainerScan)
        XCTAssertTrue(measured.canRemove)
        XCTAssertEqual(full.relatedBytes, try allocatedBytes(containerFile))
    }

    func testProtectedAppsAreMeasuredWithoutOpeningRelatedFiles() throws {
        try makeApp(relativePath: "Editor.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)/data"))
        let app = try XCTUnwrap(scanner.discover().first)
        let protected = InstalledApp(id: app.id, url: app.url, name: app.name, bundleIdentifier: app.bundleIdentifier,
                                     identity: app.identity, lastOpened: app.lastOpened, isProtected: true,
                                     vendorUninstaller: nil)
        let footprint = scanner.measure(protected, includingContainers: true)
        XCTAssertTrue(footprint.isComplete)
        XCTAssertTrue(footprint.relatedItems.isEmpty)
        XCTAssertEqual(footprint.totalBytes, footprint.bundle.bytes)
    }

    func testStaleRelatedFileAbortsBeforeTheAppIsMoved() throws {
        try makeApp(relativePath: "Editor.app")
        let preferences = library.appendingPathComponent("Preferences/\(identifier).plist")
        try makeFile(at: preferences)
        let app = try XCTUnwrap(scanner.discover().first)
        let item = try XCTUnwrap(scanner.measure(app).relatedItems.first)

        // Retain the first inode so the new item cannot reuse it.
        try FileManager.default.moveItem(at: preferences, to: preferences.appendingPathExtension("old"))
        try makeFile(at: preferences)

        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: [item], bundleUsage: scanner.measure(app).bundle), moveToTrash: { _ in
            XCTFail("A changed path must not reach the Trash operation")
            return URL(fileURLWithPath: "/")
        })

        XCTAssertTrue(result.moved.isEmpty)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.url.path))
    }

    func testRelatedFileChangedDuringRemovalStopsFurtherMoves() throws {
        try makeApp(relativePath: "Editor.app")
        let cache = library.appendingPathComponent("Caches/\(identifier)")
        let logs = library.appendingPathComponent("Logs/\(identifier)")
        try makeFile(at: cache)
        try makeFile(at: logs)
        let app = try XCTUnwrap(scanner.discover().first)
        let items = scanner.measure(app).relatedItems
        XCTAssertEqual(items.map(\.url.path), [cache.path, logs.path])

        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: items), moveToTrash: { url in
            XCTAssertEqual(url, app.url)
            let destination = url.appendingPathExtension("moved")
            try FileManager.default.moveItem(at: url, to: destination)
            try FileManager.default.moveItem(at: cache, to: cache.appendingPathExtension("old"))
            try makeFile(at: cache)
            return destination
        })

        XCTAssertEqual(result.moved, [app.url])
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logs.path))
    }

    func testOnlySelectedRelatedFilesAreMovedAndPartialFailureIsReported() throws {
        try makeApp(relativePath: "Editor.app")
        for path in ["Caches/\(identifier)", "Logs/\(identifier)", "Preferences/\(identifier).plist"] {
            try makeFile(at: library.appendingPathComponent(path))
        }
        let app = try XCTUnwrap(scanner.discover().first)
        let selected = scanner.measure(app).relatedItems.filter { $0.category != .preferences }
        XCTAssertEqual(selected.count, 2)
        var attempts: [URL] = []
        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: selected, bundleUsage: scanner.measure(app).bundle), moveToTrash: { url in
            attempts.append(url)
            if url.path.contains("/Logs/") {
                throw CocoaError(.fileWriteNoPermission)
            }
            return url
        })

        XCTAssertEqual(attempts.map(\.path), [app.url.path] + selected.map(\.url.path))
        XCTAssertEqual(result.moved.map(\.path), [app.url.path] + selected.filter { $0.category == .cache }.map(\.url.path))
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertTrue(try XCTUnwrap(result.problems.first).contains("/Logs/"))
    }

    @MainActor
    func testBatchRequestsAuthorizationOnceForAllPermissionDeniedApps() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        try makeApp(relativePath: "Viewer.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)"))
        let plans = scanner.discover().map { app in
            RemovalPlan(app: app, relatedItems: app.name == "Editor" ? scanner.measure(app).relatedItems : [])
        }
        let allowed = try XCTUnwrap(plans.first { $0.app.name == "Viewer" })
        let denied = plans.filter { $0.id != allowed.id }
        let editor = try XCTUnwrap(denied.first { $0.app.name == "Editor" })
        let cache = try XCTUnwrap(editor.relatedItems.first)
        var authorized: [[URL]] = []
        var ordinary: [URL] = []

        let result = await AppRemoval.runBatch(plans, isInUse: { _ in false }, execute: { plan in
            AppRemoval.perform(plan, moveToTrash: { url in
                ordinary.append(url)
                guard url == allowed.app.url else { throw CocoaError(.fileWriteNoPermission) }
                return url.appendingPathExtension("trashed")
            })
        }, authorize: { pending in
            AppRemoval.performAuthorized(pending, moveWithAuthorization: { approved in
                authorized.append(approved.map(\.app.url))
                return (approved.map { $0.app.url.appendingPathExtension("trashed") }, nil)
            }, moveToTrash: { url in
                ordinary.append(url)
                return url.appendingPathExtension("trashed")
            })
        })

        XCTAssertEqual(authorized, [denied.map(\.app.url)])
        XCTAssertEqual(ordinary, plans.map(\.app.url) + [cache.url])
        XCTAssertEqual(result.attempted.flatMap { $0.1.moved }.count, 4)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertFalse(result.wasCancelled)
    }

    @MainActor
    func testCancellingAuthorizationStopsBeforeMovingRelatedFiles() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)"))
        let app = try XCTUnwrap(scanner.discover().first)
        let cache = try XCTUnwrap(scanner.measure(app).relatedItems.first)
        let plan = RemovalPlan(app: app, relatedItems: [cache])
        var attempted: [URL] = []
        let result = await AppRemoval.runBatch([plan], isInUse: { _ in false }, execute: { plan in
            AppRemoval.perform(plan, moveToTrash: { url in
                attempted.append(url)
                throw POSIXError(.EACCES)
            })
        }, authorize: { pending in
            AppRemoval.performAuthorized(pending, moveWithAuthorization: { approved in
                XCTAssertEqual(approved.map(\.app.url), [app.url])
                throw CocoaError(.userCancelled)
            }, moveToTrash: { _ in
                XCTFail("Cancellation must leave the related files in place")
                return nil
            })
        })

        XCTAssertEqual(attempted, [app.url])
        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(result.attempted.isEmpty)
        XCTAssertTrue(result.problems.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.url.path))
    }

    func testOtherTrashErrorsDoNotRequestAuthorization() throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: []), moveToTrash: { _ in
            throw CocoaError(.fileWriteInvalidFileName)
        })

        XCTAssertFalse(result.requiresAuthorization)
        XCTAssertTrue(result.moved.isEmpty)
        XCTAssertEqual(result.problems.count, 1)
        XCTAssertFalse(result.wasCancelled)
    }

    func testRemovalReportsWhereEachItemLanded() throws {
        try makeApp(relativePath: "Editor.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)/data"))
        let app = try XCTUnwrap(scanner.discover().first)
        let cache = try XCTUnwrap(scanner.measure(app).relatedItems.first { $0.category == .cache })
        let plan = RemovalPlan(app: app, relatedItems: [cache], bundleUsage: scanner.measure(app).bundle)

        let result = AppRemoval.perform(plan, moveToTrash: { url in
            url.appendingPathExtension("trashed")
        })

        XCTAssertEqual(result.moved.map(\.path), [app.url.path, cache.url.path])
        XCTAssertEqual(result.trashed.map(\.original.path), [app.url.path, cache.url.path])
        XCTAssertEqual(result.trashed.map(\.trash?.path),
                       [app.url.path + ".trashed", cache.url.path + ".trashed"])
    }

    func testAuthorizedBatchReportsMovesCompletedBeforeFailure() throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)"))
        let plans = scanner.discover().map { RemovalPlan(app: $0, relatedItems: scanner.measure($0).relatedItems) }
        let first = try XCTUnwrap(plans.first)
        let destination = first.app.url.appendingPathExtension("trashed")

        let result = AppRemoval.performAuthorized(plans, moveWithAuthorization: { _ in
            ([destination], "Second bundle changed after the scan.")
        }, moveToTrash: { _ in
            XCTFail("Failed authorization must stop before moving any related files")
            return nil
        })

        XCTAssertEqual(result.problems, ["Second bundle changed after the scan."])
        XCTAssertEqual(result.attempted.flatMap { $0.1.moved }, [first.app.url])
        XCTAssertEqual(result.attempted.flatMap { $0.1.trashed }.first?.trash, destination)
    }

    func testReceiptSummaryCountsTheAppItself() throws {
        let receipt = RemovalReceipt(appName: "Editor", icon: NSImage(), trashURL: nil,
                                     relatedCount: 0, problems: [])
        XCTAssertEqual(receipt.itemCount, 1)
        XCTAssertEqual(receipt.summary, "Moved Editor to the Trash.")

        let withOne = RemovalReceipt(appName: "Editor", icon: NSImage(), trashURL: nil,
                                     relatedCount: 1, problems: [])
        XCTAssertEqual(withOne.itemCount, 2)
        XCTAssertEqual(withOne.summary, "Moved Editor and 1 related item to the Trash.")

        let withThree = RemovalReceipt(appName: "Editor", icon: NSImage(), trashURL: nil,
                                       relatedCount: 3, problems: [])
        XCTAssertEqual(withThree.itemCount, 4)
        XCTAssertEqual(withThree.summary, "Moved Editor and 3 related items to the Trash.")
    }

    func testAdministratorMoveOutcomeParsesSentinelDespiteDiagnostics() {
        let output = #"UNINSTALL_MOVES {"destinations":["/Trash/Editor.app"],"problem":"Reader changed."}"#
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 0, output: "warning\n" + output),
                       .finished([URL(fileURLWithPath: "/Trash/Editor.app")], problem: "Reader changed."))
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 1, output: "boom\n" + output),
                       .failed("boom\n" + output))
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 0,
                                                  output: "notice\nUNINSTALL_MOVE_CANCELLED"),
                       .cancelled)
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 1,
                                                  output: "notice\nUNINSTALL_MOVE_CANCELLED"),
                       .cancelled)
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 1, output: "boom"),
                       .failed("boom"))
        XCTAssertEqual(AdministratorTrash.outcome(processStatus: 0, output: ""),
                       .failed("macOS could not complete the authorized move to Trash."))
    }

    func testAdministratorMoveReportsDestinationWithLineBreaks() throws {
        let path = "/Trash/Editor\nSecond\tLine.app"
        let encoded = String(decoding: try JSONEncoder().encode(["destinations": [path]]), as: UTF8.self)
        XCTAssertEqual(
            AdministratorTrash.outcome(processStatus: 0, output: "warning\nUNINSTALL_MOVES \(encoded)\n"),
            .finished([URL(fileURLWithPath: path)], problem: nil)
        )
    }

    func testRemovalReportsMoveEvenWithoutTrashDestination() throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let result = AppRemoval.perform(RemovalPlan(app: app, relatedItems: [], bundleUsage: nil),
                                        moveToTrash: { _ in nil })
        XCTAssertEqual(result.moved, [app.url])
        XCTAssertNil(result.trashed.first?.trash)
        XCTAssertTrue(result.problems.isEmpty)
    }

    func testAlternateTrashNameStaysWithinNameLimit() {
        let shortStem = String(repeating: "A", count: 200)
        let shortName = AdministratorTrash.alternateName(for: shortStem)
        XCTAssertLessThanOrEqual(shortName.utf8.count, 255)
        XCTAssertTrue(shortName.hasPrefix(shortStem + " ("))

        let longStem = String(repeating: "B", count: 250)
        let longName = AdministratorTrash.alternateName(for: longStem)
        XCTAssertLessThanOrEqual(longName.utf8.count, 255)
        XCTAssertTrue(longName.hasPrefix("App ("))
    }

    func testRelatedSelectionDefaultsToCachesAndLogsOnly() throws {
        try makeApp(relativePath: "Editor.app")
        let items = try makeRelatedItems()
        XCTAssertFalse(items.isEmpty)

        let selection = RelatedSelection(allowsRelatedRemoval: true, items: items)
        XCTAssertEqual(selection.selectedIDs, Set(items.filter { $0.category.selectedByDefault }.map(\.id)))
        XCTAssertTrue(selection.isComplete)
        XCTAssertEqual(selection.selectedBytes,
                       items.filter { selection.selectedIDs.contains($0.id) }
                           .reduce(0) { $0 + $1.usage.bytes })
    }

    func testRelatedSelectionHonoursExplicitChecksAndUnchecks() throws {
        try makeApp(relativePath: "Editor.app")
        let items = try makeRelatedItems()
        let cache = try XCTUnwrap(items.first { $0.category == .cache })
        let logs = try XCTUnwrap(items.first { $0.category == .logs })
        let preferences = try XCTUnwrap(items.first { $0.category == .preferences })

        // Unchecking the cache keeps the log, which the user never decided about.
        let checked = RelatedSelection(allowsRelatedRemoval: true, items: items)
            .deselecting(cache).selecting(preferences)
        XCTAssertEqual(checked.selectedIDs, Set([logs.id, preferences.id]))
        XCTAssertEqual(checked.selectedBytes, logs.usage.bytes + preferences.usage.bytes)

        let none = checked.selectingNone()
        XCTAssertTrue(none.selectedIDs.isEmpty)
        XCTAssertEqual(none.selectedBytes, 0)

        let all = none.selectingAll()
        XCTAssertEqual(all.selectedIDs, Set(items.filter(\.canRemove).map(\.id)))
    }

    func testPartiallyMeasuredFolderRequiresAnExplicitCheck() throws {
        try makeApp(relativePath: "Editor.app")
        let locked = library.appendingPathComponent("Caches/\(identifier)/Locked", isDirectory: true)
        try makeFile(at: locked.appendingPathComponent("data"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let app = try XCTUnwrap(scanner.discover().first)
        let item = try XCTUnwrap(scanner.measure(app).relatedItems.first)
        XCTAssertTrue(item.requiresExplicitSelection)
        let selection = RelatedSelection(allowsRelatedRemoval: true, items: [item])
        XCTAssertTrue(selection.selectedIDs.isEmpty)
        XCTAssertTrue(selection.selectingAll().selectedIDs.isEmpty)
        XCTAssertEqual(selection.selecting(item).selectedIDs, [item.id])
        XCTAssertFalse(selection.selecting(item).isComplete)
    }

    func testRelatedSelectionKeepsDecisionsForItemsDiscoveredLater() throws {
        try makeApp(relativePath: "Editor.app")
        let first = try makeRelatedItems()
        let cache = try XCTUnwrap(first.first { $0.category == .cache })
        let preferences = try XCTUnwrap(first.first { $0.category == .preferences })

        // The user unchecks the cache and checks the preferences.
        let decided = RelatedSelection(allowsRelatedRemoval: true, items: first)
            .deselecting(cache).selecting(preferences)

        // A rescan finds a saved-state folder that was not there before.
        let savedState = library.appendingPathComponent("Saved Application State/\(identifier).savedState")
        try makeFile(at: savedState.appendingPathComponent("data"))
        let rescanned = try makeRelatedItems()
        let savedItem = try XCTUnwrap(rescanned.first { $0.url.path == savedState.path })

        let carried = RelatedSelection(allowsRelatedRemoval: true, items: rescanned,
                                       checked: decided.checked, unchecked: decided.unchecked)
        XCTAssertFalse(carried.selectedIDs.contains(cache.id), "an unchecked item stays unchecked")
        XCTAssertTrue(carried.selectedIDs.contains(preferences.id), "a checked item stays checked")
        XCTAssertFalse(carried.selectedIDs.contains(savedItem.id),
                       "a newly discovered non-default item is not selected")
    }

    func testRelatedSelectionIsEmptyForSharedAndUnverifiableRows() throws {
        try makeApp(relativePath: "Editor.app")
        let items = try makeRelatedItems()
        XCTAssertFalse(items.isEmpty)

        XCTAssertTrue(RelatedSelection(allowsRelatedRemoval: false, items: items).selectedIDs.isEmpty)

        // An item that cannot be verified never counts, even if explicitly checked.
        let cache = try XCTUnwrap(items.first { $0.category == .cache })
        let unverifiable = RelatedItem(url: cache.url, category: .cache, identity: nil,
                                       usage: .unavailable)
        let forced = RelatedSelection(allowsRelatedRemoval: true, items: [unverifiable],
                                      checked: [unverifiable.id])
        XCTAssertTrue(forced.selectedIDs.isEmpty)
        XCTAssertEqual(forced.selectedBytes, 0)
    }

    /// Creates the related files the other tests use and returns the measured items.
    private func makeRelatedItems() throws -> [RelatedItem] {
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)/data"))
        try makeFile(at: library.appendingPathComponent("Logs/\(identifier)/data"))
        try makeFile(at: library.appendingPathComponent("Preferences/\(identifier).plist"))
        try makeFile(at: library.appendingPathComponent("Application Support/\(identifier)/data"))
        let app = try XCTUnwrap(scanner.discover().first)
        return scanner.measure(app).relatedItems
    }

    func testMeasurementPrioritizesSelectionWithoutDroppingOtherApps() {
        XCTAssertEqual(ScanCoordinator.measurementOrder(count: 4, preferring: 2), [2, 0, 1, 3])
        XCTAssertEqual(ScanCoordinator.measurementOrder(count: 4, preferring: nil), [0, 1, 2, 3])
        XCTAssertEqual(ScanCoordinator.measurementOrder(count: 0, preferring: 2), [])
    }

    func testDiscoveryDistinguishesRequiredOptionalAndUninspectableLocations() async throws {
        try makeApp(relativePath: "Editor.app")
        let broken = apps.appendingPathComponent("Broken.app", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let required = root.appendingPathComponent("MissingRequired", isDirectory: true)
        let optional = root.appendingPathComponent("MissingOptional", isDirectory: true)
        let scanner = AppScanner(applicationDirectories: [apps, required, optional], libraryDirectory: library,
                                 optionalDirectories: [optional])
        let result = await scanner.discoverConcurrently()
        XCTAssertEqual(result.apps.map(\.name), ["Editor"])
        XCTAssertEqual(Set(result.incompleteLocations.map(\.lastPathComponent)), Set([required.lastPathComponent, broken.lastPathComponent]))
    }

    func testMeasuresExactMatchAdditionalLeftoverLocations() throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)

        let locations: [(path: String, category: RelatedCategory, directory: Bool)] = [
            ("LaunchAgents/\(identifier).plist", .launchAgent, false),
            ("Preferences/\(identifier)", .preferences, true),
            ("Application Scripts/\(identifier).plist", .scripts, false),
            ("PreferencePanes/\(identifier).prefPane", .preferencePane, true),
            ("Internet Plug-Ins/\(identifier).plugin", .plugin, true),
            ("QuickLook/\(identifier).qlgenerator", .quickLook, true),
            ("Application Support/CrashReporter/\(identifier)", .diagnostics, true),
            ("PreferencePanes/\(identifier)", .preferencePane, true),
            ("Internet Plug-Ins/\(identifier)", .plugin, true),
        ]
        var fixtureFiles: [URL] = []
        for location in locations {
            let url = library.appendingPathComponent(location.path)
            if location.directory {
                let leaf = url.appendingPathComponent("Contents/Info.plist")
                try makeFile(at: leaf)
                fixtureFiles.append(leaf)
            } else {
                try makeFile(at: url)
                fixtureFiles.append(url)
            }
        }

        // Similarly named neighbours must not be treated as leftovers.
        try makeFile(at: library.appendingPathComponent("LaunchAgents/\(identifier)Extra.plist"))
        try makeFile(at: library.appendingPathComponent("PreferencePanes/\(identifier)Other.prefPane/Contents/Info.plist"))
        try makeFile(at: library.appendingPathComponent("Preferences/\(identifier)Extra/Settings.plist"))

        let footprint = scanner.measure(app)
        XCTAssertTrue(footprint.isComplete)
        XCTAssertEqual(footprint.relatedItems.count, locations.count)
        XCTAssertTrue(footprint.relatedItems.allSatisfy(\.canRemove))
        XCTAssertFalse(footprint.relatedItems.contains { $0.category.selectedByDefault })
        let byPath = Dictionary(uniqueKeysWithValues: footprint.relatedItems.map { ($0.url.path, $0.category) })
        for location in locations {
            let url = library.appendingPathComponent(location.path)
            XCTAssertEqual(byPath[url.path], location.category, "missing \(location.path)")
        }
        XCTAssertNil(byPath[library.appendingPathComponent("LaunchAgents/\(identifier)Extra.plist").path])
        XCTAssertNil(byPath[library.appendingPathComponent("PreferencePanes/\(identifier)Other.prefPane").path])
        XCTAssertNil(byPath[library.appendingPathComponent("Preferences/\(identifier)Extra").path])
        let expectedBytes = try fixtureFiles.reduce(into: Int64(0)) {
            $0 += try allocatedBytes($1)
        }
        XCTAssertEqual(footprint.relatedBytes, expectedBytes)
    }

    func testHardLinksAcrossRelatedCategoriesAreCountedOnce() throws {
        try makeApp(relativePath: "Editor.app")
        let cache = library.appendingPathComponent("Caches/\(identifier)/data")
        try makeFile(at: cache)
        let log = library.appendingPathComponent("Logs/\(identifier)/data")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: cache, to: log)
        let footprint = scanner.measure(try XCTUnwrap(scanner.discover().first))
        XCTAssertEqual(footprint.relatedBytes, try allocatedBytes(cache))
    }

    func testDiscoversBundledUninstaller() throws {
        try makeApp(relativePath: "Editor.app")
        let uninstaller = try makeApp(relativePath: "Editor.app/Contents/Uninstall Editor.app")
        let detected = try XCTUnwrap(scanner.discover().first?.vendorUninstaller)
        XCTAssertEqual(detected.lastPathComponent, uninstaller.lastPathComponent)
        XCTAssertEqual(AppScanner.fileIdentity(at: detected), AppScanner.fileIdentity(at: uninstaller))
    }

    func testBundleIdentifiersWithExtraCharactersAreScanned() throws {
        let customIdentifier = "ch.lkmc.Uninstall.Editor_Tool"
        try makeApp(relativePath: "Editor.app", bundleIdentifier: customIdentifier)
        try makeFile(at: library.appendingPathComponent("Caches/\(customIdentifier)/data"))
        let app = try XCTUnwrap(scanner.discover().first)
        XCTAssertEqual(app.bundleIdentifier, customIdentifier)

        let footprint = scanner.measure(app)
        let cache = try XCTUnwrap(footprint.relatedItems.first { $0.category == .cache })
        XCTAssertTrue(cache.canRemove)
        XCTAssertTrue(footprint.isComplete)
    }

    func testUnexpectedCandidateErrorsAreVisibleInsteadOfAbsent() throws {
        try makeApp(relativePath: "Editor.app")
        // A regular file where the Caches directory should be makes lstat fail
        // with ENOTDIR for every candidate underneath it.
        try Data().write(to: library.appendingPathComponent("Caches"))
        let app = try XCTUnwrap(scanner.discover().first)

        let footprint = scanner.measure(app)
        let item = try XCTUnwrap(footprint.relatedItems.first)
        XCTAssertEqual(item.url.path, library.appendingPathComponent("Caches/\(identifier)").path)
        XCTAssertFalse(item.canRemove)
        XCTAssertFalse(footprint.isComplete)
    }

    func testAIAppResearchRequiresWebSearchAndUsesOnlyCitedLinks() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let data = Data("""
        {"status":"completed","output":[
            {"type":"web_search_call","status":"completed"},
            {"type":"message","content":[{
                "type":"output_text",
                "text":"Editor edits **documents**. \u{E200}cite\u{E202}source\u{E201}",
                "annotations":[
                    {"type":"url_citation","url":"https://editor.example/features"},
                    {"type":"url_citation","url":"https://editor.example/features"},
                    {"type":"url_citation","url":"file:///private/example"},
                    {"type":"file_citation","url":"https://unrelated.example"}
                ]
            }]}
        ]}
        """.utf8)
        let summary = try await AIAppResearch.summarize(app, provider: .openAI, apiKey: "fixture-key") { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://api.openai.com/v1/responses")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(request.httpBody)
            let bodyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(bodyObject["store"] as? Bool, false)
            XCTAssertEqual(bodyObject["tool_choice"] as? String, "required")
            XCTAssertEqual((bodyObject["tools"] as? [[String: String]])?.map { $0["type"] }, ["web_search"])
            let input = try XCTUnwrap(bodyObject["input"] as? String)
            let metadata = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String]
            XCTAssertEqual(metadata, ["name": app.name, "bundleIdentifier": app.bundleIdentifier ?? ""])
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (data, response)
        }

        let source = try XCTUnwrap(URL(string: "https://editor.example/features"))
        XCTAssertEqual(summary.explanation, "Editor edits documents.")
        XCTAssertEqual(summary.sources, [source])
        XCTAssertEqual(summary.linkedExplanation.runs.compactMap(\.link), [source])
    }

    func testVeniceAppResearchEnablesSearchAndUsesVeniceCitations() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let data = Data("""
        {"choices":[{"finish_reason":"stop","message":{"content":"Editor edits documents."}}],
         "venice_parameters":{"web_search_citations":[{"url":"https://editor.example/guide"}]}}
        """.utf8)
        let summary = try await AIAppResearch.summarize(app, provider: .venice, apiKey: "fixture-venice-key") { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://api.venice.ai/api/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-venice-key")
            let body = try XCTUnwrap(request.httpBody)
            let bodyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let parameters = bodyObject["venice_parameters"] as? [String: Any]
            XCTAssertEqual(parameters?["enable_web_search"] as? String, "on")
            XCTAssertEqual(parameters?["enable_web_citations"] as? Bool, true)
            let messages = try XCTUnwrap(bodyObject["messages"] as? [[String: String]])
            XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
            let input = try XCTUnwrap(messages.last?["content"])
            let metadata = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String]
            XCTAssertEqual(metadata, ["name": app.name, "bundleIdentifier": app.bundleIdentifier ?? ""])
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (data, response)
        }

        let source = try XCTUnwrap(URL(string: "https://editor.example/guide"))
        XCTAssertEqual(summary.explanation, "Editor edits documents.")
        XCTAssertEqual(summary.linkedExplanation.runs.compactMap(\.link), [source])
    }

    func testAIAppResearchDoesNotSendRequestsWithoutAKey() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        do {
            _ = try await AIAppResearch.summarize(app, provider: .openAI, apiKey: nil) { _ in
                XCTFail("Requests must wait until an API key is configured")
                throw URLError(.userAuthenticationRequired)
            }
            XCTFail("An API key should be required")
        } catch AIAppResearch.Failure.missingKey {
            // The transport remains unused.
        }
    }

    func testAIAppResearchRejectsAnUncitedSummary() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let data = Data("""
        {"status":"completed","output":[
            {"type":"web_search_call","status":"completed"},
            {"type":"message","content":[{"type":"output_text","text":"Editor edits files.","annotations":[]}]}
        ]}
        """.utf8)
        do {
            _ = try await AIAppResearch.summarize(app, provider: .openAI, apiKey: "fixture-key") { request in
                let url = try XCTUnwrap(request.url)
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200,
                                                              httpVersion: nil, headerFields: nil))
                return (data, response)
            }
            XCTFail("The UI needs at least one clickable source")
        } catch AIAppResearch.Failure.noSources {
            // A response's text alone is insufficient.
        }
    }

    @MainActor
    func testAppResearchSharesPendingAndCompletedLookupsAcrossSelectionChanges() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Other.app")
        let installed = scanner.discover()
        let app = try XCTUnwrap(installed.first { $0.name == "Editor" })
        let other = try XCTUnwrap(installed.first { $0.name == "Other" })
        let url = try XCTUnwrap(URL(string: "https://apps.apple.com/app/id102"))
        let profile = AppResearch.Profile(title: "Editor", publisher: nil, summary: "Edits documents.",
                                          sourceName: "Mac App Store", sourceURL: url)
        var lookups: [String: Int] = [:]
        let research = AppResearchSession(lookup: {
            lookups[$0.id, default: 0] += 1
            return $0.id == app.id ? profile : nil
        }, requestSummary: { _, _ in
            XCTFail("A catalog match must never issue a paid AI request")
            throw AIAppResearch.Failure.unavailable
        })

        research.lookUpIfNeeded(app)
        research.lookUpIfNeeded(other)
        research.lookUpIfNeeded(app)
        XCTAssertEqual(research.phase(for: app), .lookingUp)
        try await waitFor {
            research.phase(for: app) == .catalog(profile) && research.phase(for: other) == .needsSummary
        }

        let rescanned = try XCTUnwrap(scanner.discover().first { $0.id == app.id })
        research.lookUpIfNeeded(rescanned)
        research.summarize(rescanned, provider: .openAI)
        XCTAssertEqual(research.phase(for: rescanned), .catalog(profile))
        research.lookUpIfNeeded(other)
        XCTAssertEqual(research.phase(for: other), .needsSummary)
        XCTAssertEqual(lookups, [app.id: 1, other.id: 1])
    }

    @MainActor
    func testAppResearchCachesCatalogMissesAndManualAISummaries() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let url = try XCTUnwrap(URL(string: "https://editor.example/guide"))
        let summary = AIAppResearch.Summary(explanation: "Edits documents.", sources: [url])

        for catalogError in [nil, URLError(.timedOut), URLError(.cancelled)] {
            var lookups = 0
            var providers: [AIResearchProvider] = []
            let research = AppResearchSession(lookup: { _ in
                lookups += 1
                if let catalogError { throw catalogError }
                return nil
            }, requestSummary: { _, provider in
                providers.append(provider)
                return summary
            })

            let fallback: AppResearchSession.Phase = catalogError == nil ? .needsSummary : .catalogUnavailable
            research.lookUpIfNeeded(app)
            try await waitFor { research.phase(for: app) == fallback }
            research.lookUpIfNeeded(app)
            XCTAssertEqual(research.phase(for: app), fallback)
            XCTAssertTrue(providers.isEmpty, "Selecting an app must not request a paid AI search")

            research.summarize(app, provider: .venice)
            research.lookUpIfNeeded(app)
            research.summarize(app, provider: .openAI)
            XCTAssertEqual(research.phase(for: app), .summarizing)
            try await waitFor { research.phase(for: app) == .summary(summary, .venice) }
            research.lookUpIfNeeded(app)
            research.summarize(app, provider: .openAI)
            XCTAssertEqual(research.phase(for: app), .summary(summary, .venice))
            XCTAssertEqual(lookups, 1)
            XCTAssertEqual(providers, [.venice])
        }
    }

    @MainActor
    func testAppResearchInvalidatesCachedResultWhenInstallationChanges() async throws {
        let appURL = try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        var lookedUpVersions: [String?] = []
        let research = AppResearchSession(lookup: {
            lookedUpVersions.append($0.version)
            return nil
        })
        research.lookUpIfNeeded(app)
        try await waitFor { research.phase(for: app) == .needsSummary }

        var updated = app
        updated.version = "2.0"
        XCTAssertEqual(research.phase(for: updated), .idle)
        research.lookUpIfNeeded(updated)
        try await waitFor { research.phase(for: updated) == .needsSummary }

        try FileManager.default.moveItem(at: appURL, to: appURL.deletingPathExtension())
        try makeApp(relativePath: "Editor.app")
        var replacement = try XCTUnwrap(scanner.discover().first)
        replacement.version = updated.version
        XCTAssertEqual(replacement.id, updated.id)
        XCTAssertNotEqual(replacement.identity, updated.identity)
        XCTAssertEqual(research.phase(for: replacement), .idle)
        research.lookUpIfNeeded(replacement)
        try await waitFor { research.phase(for: replacement) == .needsSummary }
        XCTAssertEqual(lookedUpVersions, [app.version, "2.0", "2.0"])
    }

    func testAppResearchSkipsRequestsWithoutABundleID() async throws {
        try makeApp(relativePath: "Editor.app")
        let fixture = try XCTUnwrap(scanner.discover().first)
        let app = InstalledApp(id: fixture.id, url: fixture.url, name: fixture.name,
                               bundleIdentifier: nil, identity: fixture.identity,
                               lastOpened: nil, isProtected: false, vendorUninstaller: nil)

        let result = try await AppResearch.lookup(app) { _ in
            XCTFail("A lookup without a bundle ID must make no requests")
            return nil
        }
        XCTAssertNil(result)
    }

    func testAppResearchMatchesExactMacStoreBundleID() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let response = """
        {"results":[
            {"bundleId":"com.other.editor","kind":"mac-software","trackId":100,"trackName":"Other Editor","description":"Wrong app"},
            {"bundleId":"\(identifier)","kind":"software","trackId":101,"trackName":"Mobile Editor","description":"Wrong platform"},
            {"bundleId":"\(identifier)","kind":"mac-software","trackId":102,"trackName":"Editor","sellerName":"Publisher","description":"Edits documents."}
        ]}
        """

        let result = try await AppResearch.lookup(app) { url in
            XCTAssertEqual(url.host, "itunes.apple.com")
            let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            XCTAssertEqual(parameters, [
                URLQueryItem(name: "bundleId", value: app.bundleIdentifier),
                URLQueryItem(name: "entity", value: "macSoftware"),
            ])
            return Data(response.utf8)
        }
        let profile = try XCTUnwrap(result)
        XCTAssertEqual(profile.title, "Editor")
        XCTAssertEqual(profile.publisher, "Publisher")
        XCTAssertEqual(profile.summary, "Edits documents.")
        XCTAssertEqual(profile.sourceURL.absoluteString, "https://apps.apple.com/app/id102")
    }

    func testAppResearchFallsBackToHomebrewAndMatchesItsBundleID() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let response = """
        {"name":["Editor"],"desc":"Edits documents.",
         "artifacts":[{"uninstall":[{"quit":["com.other.editor","\(identifier)"]}]}]}
        """

        let result = try await AppResearch.lookup(app) { url in
            if url.host == "itunes.apple.com" { throw URLError(.timedOut) }

            XCTAssertEqual(url.host, "formulae.brew.sh")
            XCTAssertEqual(url.path, "/api/cask/editor.json")
            XCTAssertNil(url.query)
            return Data(response.utf8)
        }
        let profile = try XCTUnwrap(result)
        XCTAssertEqual(profile.title, "Editor")
        XCTAssertEqual(profile.summary, "Edits documents.")
        XCTAssertEqual(profile.sourceURL.absoluteString, "https://formulae.brew.sh/cask/editor")
    }

    func testAppResearchRejectsHomebrewNameOnlyMatch() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let response = """
        {"name":["Editor"],"desc":"A different app.",
         "artifacts":[{"app":["Editor.app"]},{"uninstall":[{"quit":"com.other.editor"}]}]}
        """

        let result = try await AppResearch.lookup(app) { url in
            url.host == "itunes.apple.com" ? Data(#"{"results":[]}"#.utf8) : Data(response.utf8)
        }
        XCTAssertNil(result)
    }

    func testAppResearchCanMatchCasksThatPublishOnlyAPreferencesPath() async throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let response = """
        {"name":["Editor"],"desc":"Edits documents.",
         "artifacts":[{"app":["Editor.app"]},{"zap":[{"trash":"~/Library/Preferences/\(identifier).plist"}]}]}
        """

        let result = try await AppResearch.lookup(app) { url in
            url.host == "itunes.apple.com" ? nil : Data(response.utf8)
        }
        XCTAssertEqual(result?.summary, "Edits documents.")
    }

    func testLastOpenedLabelBuckets() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func label(_ seconds: TimeInterval) -> String {
            lastOpenedLabel(now.addingTimeInterval(-seconds), now: now)
        }
        func absolute(_ seconds: TimeInterval) -> String {
            now.addingTimeInterval(-seconds).formatted(date: .abbreviated, time: .omitted)
        }
        XCTAssertEqual(label(-60), absolute(-60), "a future date falls back to absolute")
        XCTAssertEqual(label(0), "Just now")
        XCTAssertEqual(label(59), "Just now")
        XCTAssertEqual(label(60), "1 min ago")
        XCTAssertEqual(label(3_599), "59 mins ago")
        XCTAssertEqual(label(3_600), "1 hr ago")
        XCTAssertEqual(label(86_399), "23 hrs ago")
        XCTAssertEqual(label(86_400), "1 day ago")
        XCTAssertEqual(label(604_799), "6 days ago")
        XCTAssertEqual(label(604_800), absolute(604_800), "past a week it falls back to absolute")
    }

    func testSearchMatchesNameBundleIDAndPath() throws {
        try makeApp(relativePath: "Utilities/Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)

        XCTAssertTrue(appMatchesSearchTerm(app, ""))
        XCTAssertTrue(appMatchesSearchTerm(app, "   "))
        XCTAssertTrue(appMatchesSearchTerm(app, "editor"), "case-insensitive name")
        let vendorPrefix = identifier.split(separator: ".").dropLast().joined(separator: ".")
        XCTAssertTrue(appMatchesSearchTerm(app, vendorPrefix), "bundle identifier prefix")
        XCTAssertTrue(appMatchesSearchTerm(app, "utili"), "a path component")
        XCTAssertTrue(appMatchesSearchTerm(app, "Utilities/Editor.app"))
        XCTAssertTrue(appMatchesSearchTerm(app, "~/Utilities/", homePath: app.url.deletingLastPathComponent().deletingLastPathComponent().path))
        XCTAssertFalse(appMatchesSearchTerm(app, "photoshop"))
    }

    @MainActor
    func testAppFilterMatchesRowsByState() throws {
        try makeApp(relativePath: "Editor.app")
        try makeFile(at: library.appendingPathComponent("Caches/\(identifier)/data"))
        let app = try XCTUnwrap(scanner.discover().first)
        let row = AppRow(app: app, observedLaunch: nil, hasOtherInstallations: false)

        XCTAssertTrue(AppModel.row(row, matches: .all, isRunning: false))
        XCTAssertTrue(AppModel.row(row, matches: .removable, isRunning: false))
        XCTAssertFalse(AppModel.row(row, matches: .protectedApps, isRunning: false))
        XCTAssertTrue(AppModel.row(row, matches: .running, isRunning: true))
        XCTAssertFalse(AppModel.row(row, matches: .running, isRunning: false))
        XCTAssertFalse(AppModel.row(row, matches: .relatedFiles, isRunning: false))

        row.footprint = scanner.measure(app)
        XCTAssertTrue(AppModel.row(row, matches: .relatedFiles, isRunning: false))

        let protected = InstalledApp(id: app.id, url: app.url, name: app.name,
                                     bundleIdentifier: app.bundleIdentifier, identity: app.identity,
                                     lastOpened: app.lastOpened, isProtected: true,
                                     vendorUninstaller: nil)
        let protectedRow = AppRow(app: protected, observedLaunch: nil, hasOtherInstallations: false)
        XCTAssertTrue(AppModel.row(protectedRow, matches: .protectedApps, isRunning: false))
        XCTAssertFalse(AppModel.row(protectedRow, matches: .removable, isRunning: false))
    }

    @MainActor
    func testRecentlyUsedFilterUsesSixCalendarMonthsAndKeepsUnknownDates() throws {
        try makeApp(relativePath: "Editor.app")
        let fixture = try XCTUnwrap(scanner.discover().first)
        let app = InstalledApp(id: fixture.id, url: fixture.url, name: fixture.name,
                               bundleIdentifier: fixture.bundleIdentifier, identity: fixture.identity,
                               lastOpened: nil, isProtected: false, vendorUninstaller: nil)
        let row = AppRow(app: app, observedLaunch: nil, hasOtherInstallations: false)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 8, day: 31)))
        let cutoff = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))

        func isVisible(running: Bool = false) -> Bool {
            AppModel.row(row, matches: .hideRecentlyUsed, isRunning: running, now: now, calendar: calendar)
        }

        XCTAssertTrue(isVisible())
        XCTAssertFalse(isVisible(running: true))
        row.observedLaunch = cutoff.addingTimeInterval(-1)
        XCTAssertTrue(isVisible())
        XCTAssertFalse(isVisible(running: true))
        row.observedLaunch = cutoff
        XCTAssertFalse(isVisible())
        row.observedLaunch = now
        XCTAssertFalse(isVisible())
    }

    @MainActor
    func testLocalRemovalClearsDuplicateFlagAndKeepsOtherFootprint() throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Alternate/Editor.app")
        let copies = scanner.discover()
        XCTAssertEqual(copies.count, 2)
        var rows = copies.map { AppRow(app: $0, observedLaunch: nil, hasOtherInstallations: true) }
        rows[1].footprint = scanner.measure(copies[1])
        let measured = rows[1].footprint?.totalBytes
        AppModel.removeRow(copies[0], from: &rows)
        XCTAssertEqual(rows.map(\.id), [copies[1].id])
        XCTAssertEqual(rows.first?.hasOtherInstallations, false)
        XCTAssertEqual(rows.first?.footprint?.totalBytes, measured)
    }

    @MainActor
    func testPartialBatchRemovalKeepsSurvivingMeasurements() async throws {
        try makeApp(relativePath: "A.app")
        try makeApp(relativePath: "B.app")
        try makeApp(relativePath: "C.app")
        var attempts = 0
        let model = AppModel(scanner: scanner, executeRemoval: { plan in
            attempts += 1
            guard attempts == 1 else {
                return RemovalResult(moved: [], problems: ["Fixture move failed."])
            }
            return AppRemoval.perform(plan, moveToTrash: { url in
                let destination = url.appendingPathExtension("moved")
                try FileManager.default.moveItem(at: url, to: destination)
                return destination
            })
        })
        model.refresh()
        try await waitFor { !model.isScanning }

        for row in model.rows { model.setChecked(true, for: row) }
        model.tableSelection = [try XCTUnwrap(model.rows.last).id]
        model.prepareSelectedRemoval(relatedIDs: { _ in [] })
        let batch = try XCTUnwrap(model.pendingBatch)
        XCTAssertEqual(batch.plans.count, 3)
        let first = try XCTUnwrap(batch.plans.first)
        let survivors = model.rows.filter { $0.id != first.app.id }
        XCTAssertEqual(survivors.count, 2)
        XCTAssertTrue(survivors.allSatisfy { $0.footprint != nil })

        model.confirmBatch(batch)
        try await waitFor { model.receipt != nil }

        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.rows.map(\.id), survivors.map(\.id))
        XCTAssertEqual(model.rows.map(ObjectIdentifier.init), survivors.map(ObjectIdentifier.init))
        XCTAssertEqual(model.completedScans, 2)
        XCTAssertEqual(model.checkedApps, Set(survivors.map(\.id)))
        XCTAssertEqual(model.receipt?.appsMoved, 1)
        XCTAssertFalse(try XCTUnwrap(model.receipt).problems.isEmpty)
    }

    /// Apps are listed before their files are measured, and the review buttons
    /// already work then.
    @MainActor
    func testBatchReviewWaitsUntilRelatedFilesAreKnown() async throws {
        for name in ["Editor", "Reader"] {
            try makeApp(relativePath: "\(name).app", bundleIdentifier: "\(identifier).\(name)")
            try makeFile(at: library.appendingPathComponent("Caches/\(identifier).\(name)/data"))
        }
        let model = AppModel(scanner: scanner)
        let review: @MainActor @Sendable () -> Void = {
            for row in model.rows { model.setChecked(true, for: row) }
            model.prepareSelectedRemoval(relatedIDs: { Set(($0.footprint?.relatedItems ?? []).map(\.id)) })
        }

        // The change is announced before the rows are stored, and the scan leaves
        // the main actor only to measure. This task therefore runs in between.
        let listed = expectation(description: "apps listed")
        withObservationTracking { _ = model.rows } onChange: {
            Task { @MainActor in
                XCTAssertEqual(model.rows.count, 2)
                XCTAssertEqual(model.completedScans, 0)
                review()
                XCTAssertNil(model.pendingBatch, "removing the apps now would leave their caches behind")
                XCTAssertTrue(model.notice?.message.contains("Editor") ?? false, "the refusal names the apps")
                listed.fulfill()
            }
        }
        model.refresh()
        await fulfillment(of: [listed], timeout: 10)

        model.pendingBatch = nil
        try await waitFor { !model.isScanning }
        review()
        let batch = try XCTUnwrap(model.pendingBatch)
        XCTAssertEqual(batch.plans.map(\.relatedItems.count), [1, 1])
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting for the model.")
    }

    func testRemovalPlanCarriesPartialSizeAndDistinguishesUnmeasured() throws {
        try makeApp(relativePath: "Editor.app")
        let app = try XCTUnwrap(scanner.discover().first)
        let item = RelatedItem(url: app.url, category: .cache, identity: app.identity,
                               usage: DiskUsage(bytes: 5, isComplete: false))
        let bundle = DiskUsage(bytes: 10, isComplete: true)
        let plan = RemovalPlan(app: app, relatedItems: [item], bundleUsage: bundle)
        XCTAssertEqual(plan.selectedUsage?.bytes, 15)
        XCTAssertEqual(plan.selectedUsage?.isComplete, false)
        XCTAssertNil(RemovalPlan(app: app, relatedItems: []).selectedUsage)
    }

    func testMovedPathsUpdateOnlyOverlappingRelatedMeasurements() throws {
        try makeApp(relativePath: "Editor.app")
        let cache = library.appendingPathComponent("Caches/\(identifier)")
        let cacheFile = cache.appendingPathComponent("data")
        let prefs = library.appendingPathComponent("Preferences/\(identifier).plist")
        try makeFile(at: cacheFile)
        try makeFile(at: prefs)
        let footprint = scanner.measure(try XCTUnwrap(scanner.discover().first))

        XCTAssertNil(footprint.updatingAfterMove([cache.path + ".other"]))
        let withoutCache = try XCTUnwrap(footprint.updatingAfterMove([cache.path]))
        XCTAssertEqual(withoutCache.relatedItems.map(\.url.path), [prefs.path])
        let withoutData = try XCTUnwrap(footprint.updatingAfterMove([cacheFile.path]))
        let staleCache = try XCTUnwrap(withoutData.relatedItems.first)
        XCTAssertEqual(staleCache.url.path, cache.path)
        XCTAssertFalse(staleCache.canRemove)
        XCTAssertFalse(withoutData.isComplete)
        XCTAssertEqual(withoutData.bundle.bytes, footprint.bundle.bytes)
    }

    @MainActor
    func testBatchQuitsSelectedAppsBeforeMovingAnyFiles() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        let plans = scanner.discover().map { RemovalPlan(app: $0, relatedItems: []) }
        var running = Set(plans.map(\.app.id))
        let result = await AppRemoval.runBatch(plans, isInUse: { running.contains($0.app.id) }, prepare: { plan in
            running.remove(plan.app.id)
            return nil
        }, execute: { plan in
            XCTAssertTrue(running.isEmpty)
            return RemovalResult(moved: [plan.app.url], problems: [])
        })
        XCTAssertEqual(result.attempted.map { $0.0.id }, plans.map(\.id))
        XCTAssertTrue(result.problems.isEmpty)
    }

    @MainActor
    func testBatchLeavesEveryFileInPlaceWhenAnAppWillNotQuit() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        let plans = scanner.discover().map { RemovalPlan(app: $0, relatedItems: []) }
        let problem = "App is still running"
        let result = await AppRemoval.runBatch(plans, isInUse: { _ in false }, prepare: { plan in
            plan.id == plans.last?.id ? problem : nil
        }, execute: { _ in
            XCTFail("Moves must wait until every selected app is ready")
            return RemovalResult(moved: [], problems: [])
        })
        XCTAssertEqual(result.problems, [problem])
        XCTAssertTrue(result.attempted.isEmpty)
    }

    @MainActor
    func testBatchStopsAfterCancellation() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        let plans = scanner.discover().map { RemovalPlan(app: $0, relatedItems: []) }
        var attempted: [URL] = []
        let result = await AppRemoval.runBatch(plans, isInUse: { _ in false }, execute: { plan in
            attempted.append(plan.app.url)
            return RemovalResult(moved: [], problems: [], wasCancelled: true)
        })
        XCTAssertEqual(attempted, [plans[0].app.url])
        XCTAssertTrue(result.wasCancelled)
    }

    @MainActor
    func testBatchPreflightsEveryPlanBeforeMovingAndRejectsOverlappingPaths() async throws {
        try makeApp(relativePath: "Editor.app")
        try makeApp(relativePath: "Reader.app")
        let plans = scanner.discover().map { RemovalPlan(app: $0, relatedItems: []) }
        let duplicate = await AppRemoval.runBatch([plans[0], plans[0]], isInUse: { _ in false }, execute: { _ in
            XCTFail("No overlapping item may begin to move")
            return RemovalResult(moved: [], problems: [])
        })
        XCTAssertTrue(duplicate.attempted.isEmpty)
        XCTAssertFalse(duplicate.problems.isEmpty)

        try FileManager.default.moveItem(at: plans[1].app.url, to: plans[1].app.url.appendingPathExtension("old"))
        let result = await AppRemoval.runBatch(plans, isInUse: { _ in false }, execute: { _ in
            XCTFail("No item may move when a later plan has changed")
            return RemovalResult(moved: [], problems: [])
        })
        XCTAssertTrue(result.attempted.isEmpty)
        XCTAssertFalse(result.problems.isEmpty)
    }

    func testPutBackRestoresTheVerifiedItem() throws {
        let (record, trashDirectory) = try makeRecoveryRecord()
        try TrashRecovery.putBack(record, trashDirectory: { _ in trashDirectory })
        XCTAssertEqual(AppScanner.fileIdentity(at: record.original), record.itemIdentity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.trash.path))
    }

    func testPutBackRefusesOccupiedPathsAndAnItemSwappedInTrash() throws {
        let (record, trashDirectory) = try makeRecoveryRecord()
        try makeFile(at: record.original)
        let occupant = try XCTUnwrap(AppScanner.fileIdentity(at: record.original))
        XCTAssertThrowsError(try TrashRecovery.putBack(record, trashDirectory: { _ in trashDirectory }))
        XCTAssertEqual(AppScanner.fileIdentity(at: record.original), occupant)
        XCTAssertEqual(AppScanner.fileIdentity(at: record.trash), record.itemIdentity)

        try FileManager.default.removeItem(at: record.original)
        try FileManager.default.moveItem(at: record.trash, to: trashDirectory.appendingPathComponent("old"))
        try makeFile(at: record.trash)
        XCTAssertThrowsError(try TrashRecovery.putBack(record, trashDirectory: { _ in trashDirectory }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.original.path))
    }

    func testPutBackRefusesAReplacementOriginalParent() throws {
        let (record, trashDirectory) = try makeRecoveryRecord()
        let parent = record.original.deletingLastPathComponent()
        try FileManager.default.moveItem(at: parent, to: parent.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        XCTAssertThrowsError(try TrashRecovery.putBack(record, trashDirectory: { _ in trashDirectory }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.trash.path))
    }

    func testPutBackRefusesUnrecognizedTrashAndReportsDestinationPermissionErrors() throws {
        let (record, trashDirectory) = try makeRecoveryRecord()
        let other = trashDirectory.appendingPathComponent("Different Trash", isDirectory: true)
        XCTAssertThrowsError(try TrashRecovery.putBack(record, trashDirectory: { _ in other }))

        let parent = record.original.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        XCTAssertThrowsError(try TrashRecovery.putBack(record, trashDirectory: { _ in trashDirectory }))
        XCTAssertEqual(AppScanner.fileIdentity(at: record.trash), record.itemIdentity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.original.path))
    }

    private func makeRecoveryRecord() throws -> (TrashRecoveryRecord, URL) {
        let parent = root.appendingPathComponent("Original", isDirectory: true)
        let trashDirectory = root.appendingPathComponent("Fixture Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        let original = parent.appendingPathComponent("Save.txt")
        let trash = trashDirectory.appendingPathComponent("Save copy.txt")
        try makeFile(at: original)
        let identity = try XCTUnwrap(AppScanner.fileIdentity(at: original))
        let location = try XCTUnwrap(TrashRecovery.capture(original, identity: identity))
        try FileManager.default.moveItem(at: original, to: trash)
        let record = try XCTUnwrap(TrashRecovery.record(location, trash: trash, trashDirectory: { _ in trashDirectory }))
        return (record, trashDirectory)
    }

    func testCSVQuotesSeparatorsAndPreventsFormulaInterpretation() {
        XCTAssertEqual(csvTextField("Editor, \"Pro\"\n2026"), "\"Editor, \"\"Pro\"\"\n2026\"")
        XCTAssertEqual(csvTextField("  =1+1"), "\"'  =1+1\"")
        XCTAssertEqual(csvTextField("/Applications/Editor.app"), "\"/Applications/Editor.app\"")
    }

    @discardableResult
    private func makeApp(relativePath: String, bundleIdentifier: String? = nil) throws -> URL {
        let app = apps.appendingPathComponent(relativePath, isDirectory: true).standardizedFileURL
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let info = ["CFBundleIdentifier": bundleIdentifier ?? identifier, "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try makeFile(at: plist, data: data)
        return app
    }

    private func makeFile(at url: URL, data: Data = Data(repeating: 0xa3, count: 8_192)) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func allocatedBytes(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileAllocatedSizeKey])
        return Int64(try XCTUnwrap(values.fileAllocatedSize))
    }
}

/// The Uproot bed's pure layer: how related files map to strata, what the bed
/// shows as chosen, and where everything is placed.
final class RootBedTests: XCTestCase {
    private let library = URL(fileURLWithPath: "/Users/test/Library", isDirectory: true)
    private let identifier = "ch.lkmc.Uninstall.Editor"

    private func item(_ path: String, _ category: RelatedCategory, bytes: Int64 = 4_096,
                      complete: Bool = true, verified: Bool = true, needsScan: Bool = false,
                      unreadableChildren: Bool = false) -> RelatedItem {
        var usage = DiskUsage(bytes: bytes, isComplete: complete)
        usage.hasOnlyUnreadableChildren = unreadableChildren
        return RelatedItem(url: library.appendingPathComponent(path), category: category,
                           identity: verified ? FileIdentity(stat()) : nil, usage: usage, needsContainerScan: needsScan)
    }

    private func app(protected: Bool = false) -> InstalledApp {
        InstalledApp(id: "/Applications/Editor.app", url: URL(fileURLWithPath: "/Applications/Editor.app"), name: "Editor",
                     bundleIdentifier: identifier, identity: FileIdentity(stat()), lastOpened: nil,
                     isProtected: protected, vendorUninstaller: nil)
    }

    private func subject(_ items: [RelatedItem], selection: RelatedSelection? = nil, discovery: Bool = true,
                         copies: Bool = false, protected: Bool = false) -> RootBedSubject {
        let footprint = AppFootprint(bundle: DiskUsage(bytes: 1_000_000, isComplete: true), relatedItems: items,
                                     relatedInventoryComplete: true)
        let rules = selection ?? RelatedSelection(allowsRelatedRemoval: discovery && !copies && !protected, items: items)
        return RootBedSubject.make(app: app(protected: protected), footprint: footprint, selection: rules,
                                   hasCompleteDiscovery: discovery, hasOtherInstallations: copies, isRunning: false)
    }

    func testStrataOrderRelatedFilesFromRebuildableToPersonal() {
        XCTAssertEqual(Stratum(.cache), .regenerates)
        XCTAssertEqual(Stratum(.logs), .regenerates)
        XCTAssertEqual(Stratum(.diagnostics), .regenerates)
        XCTAssertEqual(Stratum(.preferences), .settings)
        XCTAssertEqual(Stratum(.savedState), .settings)
        XCTAssertEqual(Stratum(.launchAgent), .integrations)
        XCTAssertEqual(Stratum(.support), .personal)
        XCTAssertEqual(Stratum(.webData), .personal)
        XCTAssertEqual(Stratum(.container), .personal)
        // Every default-selected category sits in the shallowest stratum.
        for category in RelatedCategory.allCases where category.selectedByDefault {
            XCTAssertEqual(Stratum(category), .regenerates, "\(category)")
        }
        XCTAssertEqual(Stratum.allCases.sorted(), [.regenerates, .settings, .integrations, .personal])
    }

    func testSubjectChoosesExactlyWhatTheRemovalSelectionChooses() {
        let cache = item("Caches/\(identifier)", .cache)
        let support = item("Application Support/\(identifier)", .support)
        let partial = item("Logs/\(identifier)", .logs, complete: false, unreadableChildren: true)
        let container = item("Containers/\(identifier)", .container, complete: false, verified: false, needsScan: true)
        let unverified = item("Preferences/\(identifier).plist", .preferences, verified: false)
        let items = [cache, support, partial, container, unverified]
        let rules = RelatedSelection(allowsRelatedRemoval: true, items: items).selecting(support)
        let bed = subject(items, selection: rules)

        XCTAssertNil(bed.lock)
        XCTAssertEqual(Set(bed.chosenRoots.map(\.id)), rules.selectedIDs)
        XCTAssertEqual(Set(bed.chosenRoots.map(\.id)), [cache.id, support.id])
        let availability = Dictionary(uniqueKeysWithValues: bed.roots.map { ($0.id, $0.availability) })
        XCTAssertEqual(availability[cache.id], .selectable)
        XCTAssertEqual(availability[partial.id], .explicitOnly)
        XCTAssertEqual(availability[container.id], .unmeasured)
        XCTAssertEqual(availability[unverified.id], .unavailable)
    }

    func testSubjectLocksEveryRootWhenRelatedRemovalIsNotAllowed() {
        let items = [item("Caches/\(identifier)", .cache)]
        XCTAssertEqual(subject(items, protected: true).lock, .protectedApp)
        XCTAssertEqual(subject(items, copies: true).lock, .sharedWithCopy)
        XCTAssertEqual(subject(items, discovery: false).lock, .discoveryIncomplete)
        for bed in [subject(items, copies: true), subject(items, discovery: false)] {
            XCTAssertTrue(bed.roots.allSatisfy { $0.availability == .locked && !$0.chosen })
        }
        XCTAssertTrue(subject([]).isMeasured)
    }

    func testLabelsTellRootsOfTheSameCategoryApart() {
        let items = [item("HTTPStorages/\(identifier)", .webData),
                     item("HTTPStorages/\(identifier).binarycookies", .webData),
                     item("Cookies/\(identifier).binarycookies", .webData),
                     item("WebKit/\(identifier)", .webData),
                     item("Caches/\(identifier)", .cache)]
        let labels = RootBedSubject.labels(for: items)
        XCTAssertEqual(labels[items[0].id], "HTTPStorages")
        XCTAssertEqual(labels[items[1].id], "HTTPStorages cookies")
        XCTAssertEqual(labels[items[2].id], "Cookies")
        XCTAssertEqual(labels[items[3].id], "WebKit")
        XCTAssertEqual(labels[items[4].id], "Cache")
        XCTAssertEqual(Set(labels.values).count, labels.count)
    }

    func testLayoutPlacesEveryRootInsideItsStratumAndThePane() {
        var items: [RelatedItem] = []
        for index in 0..<7 { items.append(item("WebKit/\(identifier)-\(index)", .webData, bytes: Int64(index + 1) * 10_000)) }
        items.append(item("Caches/\(identifier)", .cache, bytes: 300_000_000))
        items.append(item("Preferences/\(identifier).plist", .preferences))
        let bed = subject(items)
        let layout = RootBedLayout(width: 380, minHeight: 300, roots: bed.roots)

        XCTAssertEqual(layout.tips.count, items.count)
        XCTAssertEqual(layout.bands.map(\.stratum), Stratum.allCases)
        for root in bed.roots {
            let tip = try! XCTUnwrap(layout.tips[root.id])
            let band = try! XCTUnwrap(layout.bands.first { $0.stratum == root.stratum })
            XCTAssertGreaterThan(tip.point.y, band.top, root.label)
            XCTAssertLessThan(tip.tagCenter.y + RootBedLayout.tagSize.height / 2, band.bottom + 1, root.label)
            XCTAssertGreaterThanOrEqual(tip.tagCenter.x - RootBedLayout.tagSize.width / 2, RootBedLayout.margin - 0.5)
            XCTAssertLessThanOrEqual(tip.tagCenter.x + RootBedLayout.tagSize.width / 2, layout.size.width - RootBedLayout.margin + 0.5)
        }
        // A root runs down a lane between label columns, so it never crosses the label
        // of a shallower root.
        for root in bed.roots {
            let lane = layout.tips[root.id]!.laneX
            for other in bed.roots where other.stratum < root.stratum {
                let tag = layout.tips[other.id]!.tagCenter.x
                XCTAssertFalse(abs(lane - tag) < RootBedLayout.tagSize.width / 2, "\(root.label) crosses \(other.label)")
            }
        }
        // Bands stack without gaps under the ground line.
        XCTAssertEqual(layout.bands.first?.top, layout.groundY)
        for (upper, lower) in zip(layout.bands, layout.bands.dropFirst()) { XCTAssertEqual(upper.bottom, lower.top) }
        // Roots pop shallow to deep.
        let orders = bed.roots.sorted { layout.tips[$0.id]!.popOrder < layout.tips[$1.id]!.popOrder }.map(\.stratum)
        XCTAssertEqual(orders, orders.sorted())
        // The icon lifts upward from a resting place on the ground.
        XCTAssertLessThan(layout.liftedIconCenter.y, layout.restIconCenter.y)
        XCTAssertLessThan(layout.restIconCenter.y, layout.groundY)
    }

    func testLayoutGivesSpareHeightToTheDeepestStratum() {
        let bed = subject([item("Caches/\(identifier)", .cache)])
        let compact = RootBedLayout(width: 380, minHeight: 0, roots: bed.roots)
        let tall = RootBedLayout(width: 380, minHeight: compact.size.height + 200, roots: bed.roots)
        XCTAssertEqual(tall.size.height, compact.size.height + 200, accuracy: 0.5)
        XCTAssertEqual(tall.bands.last!.height, compact.bands.last!.height + 200, accuracy: 0.5)
        XCTAssertEqual(tall.bands.dropLast().map(\.height), compact.bands.dropLast().map(\.height))
        XCTAssertEqual(tall.tips, compact.tips)
    }

    func testCenterOutOrderAndThickness() {
        XCTAssertEqual(RootBedLayout.centerOutOrder(0), [])
        XCTAssertEqual(RootBedLayout.centerOutOrder(1), [0])
        XCTAssertEqual(RootBedLayout.centerOutOrder(4), [1, 0, 2, 3])
        XCTAssertEqual(RootBedLayout.centerOutOrder(5), [2, 1, 3, 0, 4])
        XCTAssertEqual(RootBedLayout.thickness(bytes: 0), 1.5)
        XCTAssertEqual(RootBedLayout.thickness(bytes: 10_000), 1.5)
        XCTAssertEqual(RootBedLayout.thickness(bytes: 1_000_000_000), 11, accuracy: 0.01)
        XCTAssertEqual(RootBedLayout.thickness(bytes: 50_000_000_000), 11)
        XCTAssertLessThan(RootBedLayout.thickness(bytes: 1_000_000), RootBedLayout.thickness(bytes: 100_000_000))
        XCTAssertEqual(RootBedLayout.stableHash("abc"), RootBedLayout.stableHash("abc"))
    }

    @MainActor
    func testPullGetsHeavierWithWhatComesAlongWithinOneSwipe() {
        let alone = subject([])
        let small = subject([item("Caches/\(identifier)", .cache, bytes: 2_000_000)])
        let heavy = subject([item("Caches/\(identifier)", .cache, bytes: 250_000_000)])
        let huge = subject([item("Caches/\(identifier)", .cache, bytes: 80_000_000_000)])

        XCTAssertEqual(UprootStage.uprootThreshold(alone), 52)
        XCTAssertLessThan(UprootStage.uprootThreshold(small), UprootStage.uprootThreshold(heavy))
        XCTAssertLessThanOrEqual(UprootStage.uprootThreshold(heavy), 72)
        // Past a gigabyte the pull stops growing, so the gesture always fits one trackpad swipe.
        XCTAssertEqual(UprootStage.uprootThreshold(huge), 72)
    }

    @MainActor
    func testLettingGoFollowsThePointerAndKeepsTheBinForASecondDrag() {
        let layout = RootBedLayout(width: 400, minHeight: 0, roots: [])
        let rest = layout.restIconCenter
        let mouth = layout.binMouth

        // A flick: the soil gave with the pointer 70 pt up and the icon still 23 pt up.
        XCTAssertEqual(UprootStage.release(pointer: CGPoint(x: rest.x, y: rest.y - 70),
                                           icon: CGPoint(x: rest.x, y: rest.y - 23),
                                           layout: layout, liftedDuringDrag: true), .float)
        // Carried back over the hole, even before the icon has caught up.
        XCTAssertEqual(UprootStage.release(pointer: CGPoint(x: rest.x + 10, y: rest.y - 12),
                                           icon: CGPoint(x: rest.x + 40, y: rest.y - 60),
                                           layout: layout, liftedDuringDrag: false), .replant)
        // The drag that lifted the app can't also drop it into the bin.
        XCTAssertEqual(UprootStage.release(pointer: mouth, icon: mouth, layout: layout, liftedDuringDrag: true), .float)
        XCTAssertEqual(UprootStage.release(pointer: mouth, icon: mouth, layout: layout, liftedDuringDrag: false), .depart)
    }

    @MainActor
    func testSettledBedWakesWhenItsLayoutChanges() async throws {
        // No related files, so no root in the soil moves on a resize: only the
        // layout change itself can wake the paused timeline to move the icon.
        let bed = subject([])
        let stage = UprootStage()
        stage.present(bed.app.id)
        let palette = SoilPalette(.light, contrast: .standard)
        let icon = NSImage(size: NSSize(width: 64, height: 64))
        func draw(width: CGFloat) {
            let layout = RootBedLayout(width: width, minHeight: 300, roots: bed.roots)
            let canvas = Canvas { context, _ in
                stage.render(into: &context, subject: bed, layout: layout, image: icon, palette: palette,
                             hovered: nil, reduceMotion: false)
            }
            _ = ImageRenderer(content: canvas.frame(width: layout.size.width, height: layout.size.height)).cgImage
        }

        for _ in 0..<50 where stage.isAnimating {
            draw(width: 380)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(stage.isAnimating, "the planted icon should settle and pause the timeline")

        draw(width: 520)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(stage.isAnimating, "a wider bed moves the icon, so the timeline must run again")
    }

    func testSynthesizedEffectsAreDeterministicAndDoNotClip() {
        let effects: [SoundBoard.Effect] = [.grip, .pop(0), .pop(4), .snip, .thud, .swallow, .settle, .tick,
                                            .sweep, .land(0), .land(4), .nudge, .shakeOff]
        for effect in effects {
            let samples = SoundBoard.render(effect, sampleRate: 44_100)
            XCTAssertFalse(samples.isEmpty, "\(effect)")
            XCTAssertLessThan(samples.map(abs).max() ?? 1, 1, "\(effect)")
            XCTAssertEqual(samples, SoundBoard.render(effect, sampleRate: 44_100), "\(effect)")
            XCTAssertLessThan(Double(samples.count) / 44_100, 0.5, "\(effect)")
        }
    }
}

final class DustWallTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func monthsAgo(_ months: Double) -> Date {
        now.addingTimeInterval(-months * Dust.month)
    }

    private func tiles(_ count: Int, side: CGFloat = 80) -> [(id: String, side: CGFloat)] {
        (0..<count).map { ("t\($0)", side) }
    }

    func testDustSettlesAfterAMonthAndIsFullAtTwoYears() throws {
        XCTAssertNil(Dust.level(lastOpened: nil, isRunning: false, now: now))
        XCTAssertEqual(Dust.level(lastOpened: nil, isRunning: true, now: now), 0)
        XCTAssertEqual(Dust.level(lastOpened: monthsAgo(0.5), isRunning: false, now: now), 0)
        XCTAssertEqual(Dust.level(lastOpened: monthsAgo(1), isRunning: false, now: now), 0)
        XCTAssertEqual(Dust.level(lastOpened: now.addingTimeInterval(3_600), isRunning: false, now: now), 0)

        // Six months, the list's "Hide Used in Last 6 Months" line, already reads as dusty.
        let six = try XCTUnwrap(Dust.level(lastOpened: monthsAgo(6), isRunning: false, now: now))
        XCTAssertEqual(six, log(6) / log(24), accuracy: 0.0001)
        XCTAssertGreaterThan(six, 0.5)
        XCTAssertEqual(try XCTUnwrap(Dust.level(lastOpened: monthsAgo(24), isRunning: false, now: now)), 1, accuracy: 1e-9)
        XCTAssertEqual(Dust.level(lastOpened: monthsAgo(60), isRunning: false, now: now), 1)
        // A running app is clean however old its date.
        XCTAssertEqual(Dust.level(lastOpened: monthsAgo(30), isRunning: true, now: now), 0)

        var previous = 0.0
        for months in stride(from: 1.0, through: 30, by: 0.25) {
            let level = try XCTUnwrap(Dust.level(lastOpened: monthsAgo(months), isRunning: false, now: now))
            XCTAssertGreaterThanOrEqual(level, previous, "\(months)")
            previous = level
        }
    }

    func testAgeLabelsCountDaysWeeksMonthsAndYears() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        func day(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day)))
        }
        let today = try day(2026, 12, 14)

        XCTAssertEqual(Dust.ageLabel(today.addingTimeInterval(-2 * 86_400), now: today, calendar: calendar), "2 days ago")
        XCTAssertEqual(Dust.ageLabel(try day(2026, 12, 7), now: today, calendar: calendar), "1 week ago")
        XCTAssertEqual(Dust.ageLabel(try day(2026, 11, 2), now: today, calendar: calendar), "6 weeks ago")
        XCTAssertEqual(Dust.ageLabel(try day(2026, 10, 14), now: today, calendar: calendar), "2 months ago")
        XCTAssertEqual(Dust.ageLabel(try day(2025, 10, 14), now: today, calendar: calendar), "14 months ago")
        XCTAssertEqual(Dust.ageLabel(try day(2024, 12, 14), now: today, calendar: calendar), "2 years ago")
        XCTAssertEqual(Dust.ageLabel(try day(2021, 6, 1), now: today, calendar: calendar), "5 years ago")
        XCTAssertEqual(Dust.readout(lastOpened: nil, isRunning: false, now: today), "Last opened date unknown")
        XCTAssertEqual(Dust.readout(lastOpened: try day(2020, 1, 1), isRunning: true, now: today), "Running now")
    }

    func testTileAreaGrowsWithTheSquareRootOfTheFootprint() {
        XCTAssertEqual(Dust.side(bytes: nil), 56)
        XCTAssertEqual(Dust.side(bytes: 0), 40)
        XCTAssertEqual(Dust.side(bytes: 2_000_000), 40)
        // Sixteen times the bytes, four times the area.
        XCTAssertEqual(Dust.side(bytes: 32_000_000), 80, accuracy: 0.001)
        XCTAssertEqual(Dust.side(bytes: 1_250_000_000), 200, accuracy: 0.01)
        XCTAssertEqual(Dust.side(bytes: 12_000_000_000), 200)
    }

    func testWallKeepsTheSortOrderInRowsWithoutOverlaps() throws {
        let sides: [CGFloat] = [200, 120, 80, 80, 40, 40, 40, 160, 56, 40, 120, 200, 40]
        let items = sides.enumerated().map { (id: "app\($0.offset)", side: $0.element) }
        let width: CGFloat = 460
        let layout = DustWallLayout(width: width, items: items)

        XCTAssertEqual(layout.tiles.map(\.id), items.map(\.id))
        for (left, right) in zip(layout.tiles, layout.tiles.dropFirst()) {
            if left.row == right.row {
                XCTAssertGreaterThanOrEqual(right.frame.minX - left.frame.maxX, DustWallLayout.spacing - 0.001)
            } else {
                XCTAssertEqual(right.row, left.row + 1)
            }
        }
        for (index, tile) in layout.tiles.enumerated() {
            XCTAssertEqual(tile.frame.width, sides[index])
            XCTAssertGreaterThanOrEqual(tile.frame.minX, DustWallLayout.inset - 0.001)
            XCTAssertLessThanOrEqual(tile.frame.maxX, width - DustWallLayout.inset + 0.001)
            for other in layout.tiles[(index + 1)...] {
                XCTAssertFalse(tile.frame.intersects(other.frame), "\(tile.id) overlaps \(other.id)")
            }
        }
        let bottom = try XCTUnwrap(layout.tiles.map(\.frame.maxY).max())
        XCTAssertEqual(layout.size.height, bottom + DustWallLayout.inset, accuracy: 0.001)

        // A tile wider than a narrow pane shrinks to fit it; an empty wall keeps its insets.
        XCTAssertEqual(DustWallLayout(width: 100, items: [("big", 200)]).tiles.first?.frame.width, 72)
        XCTAssertEqual(DustWallLayout(width: 300, items: []).size, CGSize(width: 300, height: 2 * DustWallLayout.inset))
    }

    func testArrowKeysStepThroughTheOrderAndMoveBetweenRowsByPosition() {
        // Three 80 pt tiles fit a 300 pt pane: rows [t0 t1 t2] [t3 t4 t5] [t6].
        let layout = DustWallLayout(width: 300, items: tiles(7))
        XCTAssertEqual(layout.tiles.map(\.row), [0, 0, 0, 1, 1, 1, 2])

        XCTAssertEqual(layout.neighbor(of: nil, .down), "t0")
        XCTAssertEqual(layout.neighbor(of: "gone", .up), "t0")
        XCTAssertNil(layout.neighbor(of: "t0", .left))
        XCTAssertNil(layout.neighbor(of: "t0", .up))
        XCTAssertEqual(layout.neighbor(of: "t2", .right), "t3")
        XCTAssertEqual(layout.neighbor(of: "t3", .left), "t2")
        XCTAssertEqual(layout.neighbor(of: "t1", .down), "t4")
        XCTAssertEqual(layout.neighbor(of: "t4", .up), "t1")
        // The last row's only tile sits in the middle; every tile above leads to it.
        XCTAssertEqual(layout.neighbor(of: "t5", .down), "t6")
        XCTAssertEqual(layout.neighbor(of: "t6", .up), "t4")
        XCTAssertNil(layout.neighbor(of: "t6", .down))
        XCTAssertNil(layout.neighbor(of: "t6", .right))
        XCTAssertNil(DustWallLayout(width: 300, items: []).neighbor(of: nil, .down))
    }

    func testBroomReachesTilesInTheOrderItPassesThem() throws {
        let layout = DustWallLayout(width: 300, items: tiles(3))
        let row = try XCTUnwrap(layout.frame(of: "t0")).midY

        XCTAssertEqual(layout.tilesSwept(from: CGPoint(x: 0, y: row), to: CGPoint(x: 300, y: row), radius: 10),
                       ["t0", "t1", "t2"])
        XCTAssertEqual(layout.tilesSwept(from: CGPoint(x: 300, y: row), to: CGPoint(x: 0, y: row), radius: 10),
                       ["t2", "t1", "t0"])
        XCTAssertEqual(layout.tilesSwept(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 300, y: 0), radius: 3), [])

        // The broom's head reaches a tile when its edge comes within the radius.
        let middle = try XCTUnwrap(layout.frame(of: "t1"))
        let above = CGPoint(x: middle.midX, y: middle.minY - 20)
        XCTAssertEqual(layout.tilesSwept(from: above, to: CGPoint(x: middle.midX, y: middle.minY - 11), radius: 10), [])
        XCTAssertEqual(layout.tilesSwept(from: above, to: CGPoint(x: middle.midX, y: middle.minY - 9), radius: 10), ["t1"])
        XCTAssertEqual(DustWallLayout.distance(from: CGPoint(x: middle.midX, y: middle.midY), to: middle), 0)
    }

    func testBroomCollectsDustyAppsAndRecentOnesOnlyOnASecondPass() {
        let kinds: [String: DustSweep.Kind] = ["old": .dusty, "new": .clean, "safari": .protected, "kept": .dusty]
        func kind(_ id: String) -> DustSweep.Kind { kinds[id] ?? .clean }
        func inPan(_ id: String) -> Bool { id == "kept" }
        func reached(_ id: String, _ outcome: DustSweep.Outcome) -> DustSweep.Reached { .init(id: id, outcome: outcome) }

        var sweep = DustSweep()
        XCTAssertEqual(sweep.advance(touched: ["old", "new"], kind: kind, inPan: inPan, now: 0),
                       [reached("old", .collected), reached("new", .resisted)])
        // Still under the broom: nothing new happens.
        XCTAssertEqual(sweep.advance(touched: ["new"], kind: kind, inPan: inPan, now: 0.1), [])
        // Off it and back within four seconds: the second pass takes it.
        XCTAssertEqual(sweep.advance(touched: [], kind: kind, inPan: inPan, now: 0.2), [])
        XCTAssertEqual(sweep.advance(touched: ["new"], kind: kind, inPan: inPan, now: 1), [reached("new", .collected)])
        XCTAssertEqual(sweep.advance(touched: ["safari", "kept"], kind: kind, inPan: inPan, now: 1.1),
                       [reached("safari", .refused), reached("kept", .alreadyInPan)])

        // Resistance outlasts a lifted broom, but only for the second-sweep window.
        var again = DustSweep()
        _ = again.advance(touched: ["new"], kind: kind, inPan: inPan, now: 0)
        again.lift()
        XCTAssertEqual(again.advance(touched: ["new"], kind: kind, inPan: inPan, now: 3.5), [reached("new", .collected)])
        var late = DustSweep()
        _ = late.advance(touched: ["new"], kind: kind, inPan: inPan, now: 0)
        late.lift()
        XCTAssertEqual(late.advance(touched: ["new"], kind: kind, inPan: inPan, now: 4.5), [reached("new", .resisted)])
    }

    func testResistanceNoteNamesWhyAnAppCountsAsRecent() {
        XCTAssertEqual(DustSweep.resistanceNote(name: "Mail", level: 0, isRunning: true),
                       "Mail is running. Sweep it again within a few seconds to add it.")
        XCTAssertEqual(DustSweep.resistanceNote(name: "Quarry", level: nil, isRunning: false),
                       "Quarry has no known last-opened date. Sweep it again within a few seconds to add it.")
        XCTAssertEqual(DustSweep.resistanceNote(name: "Inkwell", level: 0, isRunning: false),
                       "Inkwell was opened in the last month. Sweep it again within a few seconds to add it.")
    }

    func testManifestTallyCountsWhatMovesAndWhatStays() {
        XCTAssertEqual(UprootManifest.tally(moving: 1, staying: 0), "1 item moves")
        XCTAssertEqual(UprootManifest.tally(moving: 3, staying: 1), "3 items move and 1 stays")
        XCTAssertEqual(UprootManifest.tally(moving: 3, staying: 7), "3 items move and 7 stay")
    }

    func testDustNoiseIsDeterministicAndInRange() {
        var first = DustNoise(seed: 42)
        var second = DustNoise(seed: 42)
        for _ in 0..<1_000 {
            let value = first.unit()
            XCTAssertEqual(value, second.unit())
            XCTAssertTrue((0..<1).contains(value))
        }
    }
}
