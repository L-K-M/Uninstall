import Darwin
import Foundation

enum AdministratorTrash {
    enum MoveOutcome: Equatable {
        case finished([URL], problem: String?)
        case cancelled
        case failed(String)
    }

    private struct VerifiedPath: Encodable {
        let path: String
        let device: String
        let inode: String
        let birth: Double

        init(_ url: URL, identity: FileIdentity) throws {
            guard AppScanner.isDirectPath(url), AppScanner.fileIdentity(at: url) == identity else {
                throw MoveError("\(url.path) changed after the scan. Scan again before removing it.")
            }
            path = try physicalPath(for: url)
            device = String(identity.device)
            inode = String(identity.inode)
            birth = Double(identity.createdSeconds) + Double(identity.createdNanoseconds) / 1_000_000_000
        }
    }

    private struct Request: Encodable {
        let source: VerifiedPath
        let trash: VerifiedPath
        let related: [VerifiedPath]
        let alternateName: String

        init(_ plan: RemovalPlan) throws {
            let app = plan.app
            guard !app.isProtected, app.url.pathExtension.lowercased() == "app" else {
                throw MoveError("The app could not be verified. Scan again before removing it.")
            }
            source = try VerifiedPath(app.url, identity: app.identity)
            related = try plan.relatedItems.map { item in
                guard item.canRemove, let identity = item.identity else {
                    throw MoveError("\(item.url.path) could not be verified.")
                }
                return try VerifiedPath(item.url, identity: identity)
            }
            let trashURL = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                       appropriateFor: app.url, create: true)
            guard let trashIdentity = AppScanner.fileIdentity(at: trashURL),
                  trashIdentity.device == app.identity.device else {
                throw MoveError("The Trash on this volume could not be verified.")
            }
            trash = try VerifiedPath(trashURL, identity: trashIdentity)
            alternateName = AdministratorTrash.alternateName(for: app.url.deletingPathExtension().lastPathComponent)
        }
    }

    static func move(_ plans: [RemovalPlan]) throws -> (destinations: [URL], problem: String?) {
        let requests = try plans.map(Request.init)
        guard !requests.isEmpty else { return ([], nil) }
        let input = String(decoding: try JSONEncoder().encode(requests), as: UTF8.self)
        let arguments = [
            "-e", authorizationScript, "--", renameScript,
            input, String(getuid()), String(RENAME_EXCL | RENAME_NOFOLLOW_ANY), String(EEXIST)
        ]

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch outcome(processStatus: process.terminationStatus, output: result) {
        case .finished(let destinations, let problem):
            return (destinations, problem)
        case .cancelled:
            throw CocoaError(.userCancelled)
        case .failed(let message):
            throw MoveError(message)
        }
    }

    private struct MoveReport: Decodable {
        let destinations: [String]
        let problem: String?
    }

    // The script reports completed moves even when a later move fails.
    static func outcome(processStatus: Int32, output: String) -> MoveOutcome {
        let lines = output.split(separator: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let sentinel = "UNINSTALL_MOVES "
        if processStatus == 0, let line = lines.first(where: { $0.hasPrefix(sentinel) }),
           let report = try? JSONDecoder().decode(MoveReport.self, from: Data(line.dropFirst(sentinel.count).utf8)),
           report.destinations.allSatisfy({ $0.hasPrefix("/") }) {
            return .finished(report.destinations.map { URL(fileURLWithPath: $0) }, problem: report.problem)
        }
        if lines.contains("UNINSTALL_MOVE_CANCELLED") { return .cancelled }
        return .failed(failureMessage(output))
    }

    private static func failureMessage(_ output: String) -> String {
        output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "macOS could not complete the authorized move to Trash."
            : output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Keep the fallback name within the filesystem name limit even for long stems.
    static func alternateName(for stem: String) -> String {
        let suffix = " (\(UUID().uuidString)).app"
        let base = stem.utf8.count <= 255 - suffix.utf8.count ? stem : "App"
        return base + suffix
    }

    private static func physicalPath(for url: URL) throws -> String {
        guard let path = url.withUnsafeFileSystemRepresentation({ representation -> UnsafeMutablePointer<CChar>? in
            guard let representation else { return nil }
            return realpath(representation, nil)
        }) else {
            throw MoveError("The path could not be resolved. Scan again before removing the app.")
        }
        defer { free(path) }
        return String(cString: path)
    }

    private struct MoveError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) {
            errorDescription = message
        }
    }

    private static let authorizationScript = #"""
    on run arguments
        set commandLine to "/usr/bin/osascript -l JavaScript -e " & quoted form of item 1 of arguments & " --"
        repeat with argumentValue in items 2 thru -1 of arguments
            set commandLine to commandLine & " " & quoted form of (contents of argumentValue)
        end repeat
        try
            return do shell script commandLine with prompt "Uninstall needs administrator permission to move apps to the Trash." with administrator privileges
        on error messageText number errorNumber
            if errorNumber is -128 then return "UNINSTALL_MOVE_CANCELLED"
            error messageText number errorNumber
        end try
    end run
    """#

    // Recheck both directory identities after authentication. The exclusive rename
    // stays on one volume, cannot overwrite a Trash item, and rejects symbolic links.
    private static let renameScript = #"""
    ObjC.import("Foundation");
    ObjC.bindFunction("renamex_np", ["int", ["char *", "char *", "unsigned int"]]);
    ObjC.bindFunction("__error", ["int *", []]);
    ObjC.bindFunction("strerror", ["char *", ["int"]]);

    function verifyFile(file, directoryOnly) {
        const attributes = $.NSFileManager.defaultManager.attributesOfItemAtPathError($(file.path), null);
        const type = attributes.isNil() ? "" : ObjC.unwrap(attributes.objectForKey($.NSFileType));
        if ((type !== "NSFileTypeDirectory" && (directoryOnly || type !== "NSFileTypeRegular"))
            || ObjC.unwrap(attributes.objectForKey($.NSFileSystemNumber).stringValue) !== file.device
            || ObjC.unwrap(attributes.objectForKey($.NSFileSystemFileNumber).stringValue) !== file.inode
            || Math.abs(attributes.objectForKey($.NSFileCreationDate).timeIntervalSince1970 - file.birth) > 0.000001) {
            throw new Error(file.path + " changed after the scan. Scan again before removing it.");
        }
        return attributes;
    }

    function verifyRequest(request, uid) {
        verifyFile(request.source, true);
        request.related.forEach(item => verifyFile(item, false));
        const trashAttributes = verifyFile(request.trash, true);
        if (ObjC.unwrap(trashAttributes.objectForKey($.NSFileOwnerAccountID).stringValue) !== uid) {
            throw new Error("The Trash does not belong to the signed-in user.");
        }
    }

    function move(request, uid, flags, exists) {
        verifyRequest(request, uid);
        const source = request.source.path;
        const trash = request.trash.path;
        const originalName = source.slice(source.lastIndexOf("/") + 1);
        if ($.renamex_np(source, trash + "/" + originalName, flags) === 0) {
            return trash + "/" + originalName;
        }
        let failure = $.__error()[0];
        if (failure === exists) {
            verifyRequest(request, uid);
            if ($.renamex_np(source, trash + "/" + request.alternateName, flags) === 0) {
                return trash + "/" + request.alternateName;
            }
            failure = $.__error()[0];
        }
        throw new Error(source + "\n" + $.strerror(failure));
    }

    function run(args) {
        const [input, uid, flags, exists] = args;
        const requests = JSON.parse(input);
        const report = { destinations: [] };
        try {
            requests.forEach(request => verifyRequest(request, uid));
            for (const request of requests) {
                report.destinations.push(move(request, uid, Number(flags), Number(exists)));
            }
        } catch (error) {
            report.problem = error.message;
        }
        return "UNINSTALL_MOVES " + JSON.stringify(report);
    }
    """#
}
